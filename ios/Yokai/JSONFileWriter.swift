import Foundation

// A single queue per file keeps older snapshots from overwriting newer ones.
// Mutable failure state is confined to queue; each input is a value snapshot.
final class JSONFileWriter<Value: Encodable & Sendable>: @unchecked Sendable {
    private let file: URL
    private let queue = DispatchQueue(label: "com.wyih.yokai.json-writer", qos: .utility)
    private var failure: Error?

    init(file: URL) { self.file = file }
    private func persist(_ value: Value) {
        do {
            try JSONEncoder().encode(value).write(to: file, options: .atomic)
            failure = nil
        } catch { failure = error }
    }
    func write(_ value: Value, completion: @escaping @MainActor (String?) -> Void) {
        queue.async {
            self.persist(value)
            let message = self.failure?.localizedDescription
            DispatchQueue.main.async { completion(message) }
        }
    }
    // A lifecycle checkpoint must follow any progress writes already in flight.
    func writeSynchronously(_ value: Value) throws {
        try queue.sync {
            persist(value)
            if let failure { throw failure }
        }
    }
    func flush() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                if let failure = self.failure { continuation.resume(throwing: failure) }
                else { continuation.resume() }
            }
        }
    }
}
