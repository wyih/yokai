import java.nio.file.*;
import java.util.*;
import java.util.zip.*;
import org.objectweb.asm.*;

/** Prepare dependency bytecode for OpenJDK Mobile and current extension APIs. */
public class ModernizeBytecode {
    // Extensions check for optional host methods at runtime, but verification
    // resolves the value classes in both branches before those checks can run.
    private static final String MODEL = "eu/kanade/tachiyomi/source/model/";
    private record Member(String name, String outer, String simple, int access) {}

    private static Map<String,List<Member>> addModelTypes(ZipFile host, ZipFile api, ZipOutputStream out) throws Exception {
        Map<String,List<Member>> members = new HashMap<>();
        int added = 0;
        for (var entry : Collections.list(api.entries())) {
            String path = entry.getName();
            if (!(path.startsWith(MODEL + "SManga$") || path.startsWith(MODEL + "SChapter$"))
                    || !path.endsWith(".class") || path.endsWith("$Companion.class")
                    || path.endsWith("$DefaultImpls.class") || host.getEntry(path) != null) continue;
            byte[] bytes = api.getInputStream(entry).readAllBytes();
            // Keep InnerClasses symmetric for reflection and Java clients of the original host.
            new ClassReader(bytes).accept(new ClassVisitor(Opcodes.ASM9) {
                public void visitInnerClass(String name, String outer, String simple, int access) {
                    if (path.equals(name + ".class") && outer != null && host.getEntry(outer + ".class") != null)
                        members.computeIfAbsent(outer + ".class", k -> new ArrayList<>())
                            .add(new Member(name, outer, simple, access));
                }
            }, ClassReader.SKIP_CODE | ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);
            out.putNextEntry(new ZipEntry(path));
            out.write(bytes);
            out.closeEntry();
            added++;
        }
        System.out.println("Added " + added + " upstream extension model types");
        return members;
    }

    public static void main(String[] args) throws Exception {
        Path input = Path.of(args[0]), output = Path.of(args[1]);
        int changed = 0, groups = 0;
        try (ZipFile jar = new ZipFile(input.toFile());
             ZipFile api = new ZipFile(args[2]);
             ZipOutputStream zip = new ZipOutputStream(Files.newOutputStream(output))) {
            var members = addModelTypes(jar, api, zip);
            for (var entry : java.util.Collections.list(jar.entries())) {
                byte[] bytes = jar.getInputStream(entry).readAllBytes();
                boolean legacy = entry.getName().endsWith(".class") && new ClassReader(bytes).readShort(6) < Opcodes.V1_6;
                // Current extensions instantiate Group directly; it has no abstract methods.
                boolean group = entry.getName().equals("eu/kanade/tachiyomi/source/model/Filter$Group.class");
                var nested = members.getOrDefault(entry.getName(), List.of());
                if (legacy || group || !nested.isEmpty() || entry.getName().equals("eu/kanade/tachiyomi/source/model/Filter.class")) {
                    ClassWriter writer = new ClassWriter(legacy ? ClassWriter.COMPUTE_FRAMES : 0);
                    new ClassReader(bytes).accept(new ClassVisitor(Opcodes.ASM9, writer) {
                        public void visit(int version, int access, String name, String signature, String parent, String[] interfaces) {
                            super.visit(legacy ? Opcodes.V1_8 : version, group ? access & ~Opcodes.ACC_ABSTRACT : access, name, signature, parent, interfaces);
                        }
                        public void visitInnerClass(String name, String outerName, String innerName, int access) {
                            super.visitInnerClass(name, outerName, innerName, name.equals("eu/kanade/tachiyomi/source/model/Filter$Group") ? access & ~Opcodes.ACC_ABSTRACT : access);
                        }
                        public void visitEnd() {
                            for (Member m : nested) super.visitInnerClass(m.name(), m.outer(), m.simple(), m.access());
                            super.visitEnd();
                        }
                    }, legacy ? ClassReader.SKIP_FRAMES : 0);
                    bytes = writer.toByteArray();
                    if (legacy) changed++;
                    if (group) groups++;
                }
                zip.putNextEntry(new ZipEntry(entry.getName()));
                zip.write(bytes);
                zip.closeEntry();
            }
        }
        System.out.println("Added modern verification frames to " + changed + " legacy dependency classes");
        System.out.println("Enabled direct construction of " + groups + " filter Group API class");
    }
}
