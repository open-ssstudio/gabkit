import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.StandardCopyOption;
import java.nio.file.attribute.PosixFilePermissions;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashSet;
import java.util.List;
import javax.xml.parsers.DocumentBuilderFactory;
import javax.xml.transform.OutputKeys;
import javax.xml.transform.TransformerFactory;
import javax.xml.transform.dom.DOMSource;
import javax.xml.transform.stream.StreamResult;
import org.w3c.dom.Attr;
import org.w3c.dom.Document;
import org.w3c.dom.Element;
import org.w3c.dom.Node;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.PosixFilePermission;
import java.time.LocalDateTime;
import java.util.Arrays;
import java.util.Locale;
import java.util.Set;
import java.util.stream.Collectors;
import java.util.zip.CRC32;
import java.util.zip.CheckedInputStream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

final class AndroidApk {
    private static final LocalDateTime ZIP_TIME = LocalDateTime.of(1980, 1, 1, 0, 0, 2);

    public static void main(String[] args) throws IOException, InterruptedException {
        switch (args[0]) {
            case "pack" -> pack(Path.of(args[1]), args);
            case "check-assets" -> checkAssets(Path.of(args[1]));
            case "debug-key" -> debugKey(Path.of(args[1]), args[2]);
            case "gradle" -> GradleBuild.run(Arrays.copyOfRange(args, 1, args.length));
            default -> throw new IllegalArgumentException("Unknown APK tool action: " + args[0]);
        }
    }

    private static void checkAssets(Path root) throws IOException {
        try (var paths = Files.walk(root)) {
            var link = paths.filter(Files::isSymbolicLink).findFirst();
            if (link.isPresent()) {
                throw new IOException("Android APK assets cannot contain symlinks: " + link.get());
            }
        }
    }

    private static void pack(Path output, String[] args) throws IOException {
        try (var zip = new ZipOutputStream(new BufferedOutputStream(Files.newOutputStream(output)))) {
            copyArchive(zip, Path.of(args[2]), false);
            copyArchive(zip, Path.of(args[3]), true);
            addFile(zip, Path.of(args[4]), "lib/arm64-v8a/libmain.so", true);
            addFile(zip, Path.of(args[5]), "lib/x86_64/libmain.so", true);
            if (args.length > 6) {
                var extensions = Arrays.stream(args, 7, args.length)
                    .map(type -> type.toLowerCase(Locale.ROOT)).collect(Collectors.toSet());
                addAssets(zip, Path.of(args[6]).resolve("assets"), extensions);
            }
        }
    }

    private static void copyArchive(ZipOutputStream zip, Path source, boolean stored) throws IOException {
        try (var archive = new ZipFile(source.toFile())) {
            var entries = archive.entries();
            while (entries.hasMoreElements()) {
                var input = entries.nextElement();
                var entry = entry(input.getName(), stored || input.getMethod() == ZipEntry.STORED);
                if (entry.getMethod() == ZipEntry.STORED) {
                    entry.setSize(input.getSize());
                    entry.setCrc(input.getCrc());
                }
                zip.putNextEntry(entry);
                try (var data = archive.getInputStream(input)) {
                    data.transferTo(zip);
                }
                zip.closeEntry();
            }
        }
    }

    private static void addAssets(ZipOutputStream zip, Path root, Set<String> extensions) throws IOException {
        if (Files.notExists(root)) return; // The staged tree may be empty.
        try (var paths = Files.walk(root)) {
            for (Path file : paths.filter(Files::isRegularFile).sorted().toList()) {
                String name = file.getFileName().toString();
                int dot = name.lastIndexOf('.');
                boolean stored = dot >= 0 && extensions.contains(name.substring(dot + 1).toLowerCase(Locale.ROOT));
                String relative = root.relativize(file).toString().replace(file.getFileSystem().getSeparator(), "/");
                addFile(zip, file, "assets/" + relative, stored);
            }
        }
    }

    private static void addFile(ZipOutputStream zip, Path file, String name, boolean stored) throws IOException {
        var entry = entry(name, stored);
        if (stored) {
            // ZIP requires the size and CRC before the data for stored entries.
            var crc = new CRC32();
            try (var input = new CheckedInputStream(Files.newInputStream(file), crc)) {
                entry.setSize(input.transferTo(OutputStream.nullOutputStream()));
            }
            entry.setCrc(crc.getValue());
        }
        zip.putNextEntry(entry);
        Files.copy(file, zip);
        zip.closeEntry();
    }

    private static ZipEntry entry(String name, boolean stored) {
        var entry = new ZipEntry(name);
        entry.setTimeLocal(ZIP_TIME);
        entry.setMethod(stored ? ZipEntry.STORED : ZipEntry.DEFLATED);
        return entry;
    }

    private static void debugKey(Path directory, String keytool) throws IOException, InterruptedException {
        Files.createDirectories(directory);
        Path key = directory.resolve("debug.keystore");
        if (!Files.isRegularFile(key)) {
            Path temp = Files.createTempDirectory(directory, "key-");
            Path candidate = temp.resolve(key.getFileName());
            try {
                int status = new ProcessBuilder(
                    keytool, "-J-XX:-UsePerfData", "-genkeypair", "-keystore", candidate.toString(),
                    "-storepass", "android", "-keypass", "android", "-alias", "androiddebugkey",
                    "-keyalg", "RSA", "-keysize", "2048", "-validity", "10000",
                    "-dname", "CN=Android Debug,O=Android,C=US"
                ).inheritIO().start().waitFor();
                if (status != 0) throw new IOException("keytool exited with status " + status);
                if (candidate.getFileSystem().supportedFileAttributeViews().contains("posix")) {
                    Files.setPosixFilePermissions(candidate, Set.of(
                        PosixFilePermission.OWNER_READ, PosixFilePermission.OWNER_WRITE));
                }
                try {
                    Files.createLink(key, candidate);
                } catch (FileAlreadyExistsException concurrentBuild) {
                    // Another build published a complete key first.
                }
            } finally {
                Files.deleteIfExists(candidate);
                Files.delete(temp);
            }
        }
    }
}

/** The opt-in Gradle packaging path (host/android_gradle.zig): sync the generated project, run Gradle, copy the outputs. */
final class GradleBuild {
    private static final Set<String> KEEP = Set.of(".gradle", "build", ".kotlin", "local.properties", "app/build", "app/.cxx");

    static void run(String[] args) throws IOException, InterruptedException {
        var project = Path.of(args[0]);
        var cacheRoot = Path.of(args[1]);
        var sdkRoot = args[2];
        String appId = args[3];
        Path outApk = null, outAab = null;
        boolean offline = false;
        String launcher = null, ks = null, alias = null, store = null, key = null, updateLocks = null;
        for (int i = 4; i < args.length; i++) {
            switch (args[i]) {
                case "--offline" -> offline = true;
                case "--launcher" -> launcher = args[++i];
                case "--update-locks" -> updateLocks = args[++i];
                case "--ks" -> ks = args[++i];
                case "--alias" -> alias = args[++i];
                case "--store" -> store = args[++i];
                case "--key" -> key = args[++i];
                case "--apk" -> outApk = Path.of(args[++i]);
                case "--aab" -> outAab = Path.of(args[++i]);
                default -> throw new IllegalArgumentException("Unknown gradle option: " + args[i]);
            }
        }

        var work = cacheRoot.resolve("gabkit-gradle").resolve(appId + (updateLocks != null ? "-update" : ""));
        sync(project, work);
        mergeManifests(project.resolve("fragments"), work.resolve("app/src/release/AndroidManifest.xml"));
        Files.writeString(work.resolve("local.properties"), "sdk.dir=" + sdkRoot.replace("\\", "\\\\") + "\n");
        Files.setPosixFilePermissions(work.resolve("gradlew"), PosixFilePermissions.fromString("rwxr-xr-x"));

        var command = new ArrayList<String>();
        if (launcher != null) command.add(launcher);
        command.add("./gradlew");
        command.addAll(List.of("--console=plain", ":app:assembleRelease", ":app:bundleRelease"));
        if (launcher == null) command.add("--no-daemon"); // the launcher adds its own limits and --no-daemon
        if (offline) command.add("--offline");
        if (updateLocks != null) command.addAll(List.of("--write-locks", "--write-verification-metadata", "sha256"));
        // Gradle logs notes on stderr even on success: show its output on stdout, or on stderr when the build fails.
        var builder = new ProcessBuilder(command).directory(work.toFile()).redirectErrorStream(true);
        var env = builder.environment();
        env.put("ANDROID_HOME", sdkRoot);
        env.remove("ANDROID_SDK_ROOT");
        if (ks != null) {
            env.put("GABKIT_KEYSTORE", ks);
            env.put("GABKIT_KEY_ALIAS", alias);
            env.put("GABKIT_STORE_PASSWORD", secret(store));
            env.put("GABKIT_KEY_PASSWORD", key != null ? secret(key) : secret(store));
        }
        var process = builder.start();
        byte[] log = process.getInputStream().readAllBytes();
        int status = process.waitFor();
        (status == 0 ? System.out : System.err).write(log);
        if (status != 0) throw new IOException("Gradle exited with status " + status);

        if (updateLocks != null) {
            var dest = Path.of(updateLocks);
            Files.createDirectories(dest);
            Files.copy(work.resolve("app/gradle.lockfile"), dest.resolve("gradle.lockfile"), StandardCopyOption.REPLACE_EXISTING);
            Files.copy(work.resolve("gradle/verification-metadata.xml"), dest.resolve("verification-metadata.xml"), StandardCopyOption.REPLACE_EXISTING);
            return;
        }
        Files.copy(work.resolve("app/build/outputs/apk/release/app-release.apk"), outApk, StandardCopyOption.REPLACE_EXISTING);
        Files.copy(work.resolve("app/build/outputs/bundle/release/app-release.aab"), outAab, StandardCopyOption.REPLACE_EXISTING);
    }

    private static String secret(String spec) throws IOException {
        int colon = spec.indexOf(':');
        String value = spec.substring(colon + 1);
        return switch (spec.substring(0, colon)) {
            case "env" -> {
                String text = System.getenv(value);
                if (text == null) throw new IOException("Environment variable " + value + " is not set");
                yield text;
            }
            case "file" -> Files.readString(Path.of(value)).stripTrailing();
            default -> value;
        };
    }

    /** Make {@code work} equal to {@code project}, keeping Gradle's own state and rewriting only changed files. */
    private static void sync(Path project, Path work) throws IOException {
        Files.createDirectories(work);
        var wanted = new HashSet<String>();
        try (var paths = Files.walk(project)) {
            for (Path file : paths.filter(Files::isRegularFile).toList()) wanted.add(project.relativize(file).toString());
        }
        try (var paths = Files.walk(work)) {
            for (Path file : paths.sorted(Comparator.reverseOrder()).toList()) {
                if (file.equals(work)) continue;
                String relative = work.relativize(file).toString();
                if (KEEP.stream().anyMatch(keep -> relative.equals(keep) || relative.startsWith(keep + "/"))) continue;
                if (Files.isDirectory(file)) {
                    try (var children = Files.list(file)) {
                        if (children.findAny().isEmpty()) Files.delete(file);
                    }
                } else if (!wanted.contains(relative)) {
                    Files.delete(file);
                }
            }
        }
        for (String relative : wanted) {
            Path from = project.resolve(relative), to = work.resolve(relative);
            if (Files.isRegularFile(to) && Files.mismatch(from, to) < 0) continue;
            Files.createDirectories(to.getParent());
            Files.copy(from, to, StandardCopyOption.REPLACE_EXISTING);
        }
    }

    /** Fold every fragment (a complete AndroidManifest.xml) into one overlay manifest for the release variant. */
    private static void mergeManifests(Path fragments, Path overlay) throws IOException {
        if (!Files.isDirectory(fragments)) return;
        List<Path> files;
        try (var paths = Files.list(fragments)) {
            files = paths.filter(p -> p.toString().endsWith(".xml")).sorted().toList();
        }
        if (files.isEmpty()) return;
        try {
            var factory = DocumentBuilderFactory.newInstance();
            factory.setNamespaceAware(true);
            factory.setFeature("http://apache.org/xml/features/disallow-doctype-decl", true);
            Document out = null;
            for (Path file : files) {
                Document fragment = factory.newDocumentBuilder().parse(file.toFile());
                if (out == null) {
                    out = fragment;
                    continue;
                }
                mergeChildren(out, out.getDocumentElement(), fragment.getDocumentElement());
            }
            Files.createDirectories(overlay.getParent());
            var transformer = TransformerFactory.newInstance().newTransformer();
            transformer.setOutputProperty(OutputKeys.INDENT, "yes");
            transformer.transform(new DOMSource(out), new StreamResult(overlay.toFile()));
        } catch (Exception failure) {
            throw new IOException("Cannot merge manifest fragments: " + failure.getMessage(), failure);
        }
    }

    private static void mergeChildren(Document out, Element target, Element source) {
        var attributes = source.getAttributes();
        for (int i = 0; i < attributes.getLength(); i++) {
            var attribute = (Attr) out.importNode(attributes.item(i), true);
            if (!attribute.getName().startsWith("xmlns") && !target.hasAttributeNS(attribute.getNamespaceURI(), attribute.getLocalName())) {
                target.setAttributeNodeNS(attribute);
            }
        }
        for (Node child = source.getFirstChild(); child != null; child = child.getNextSibling()) {
            if (child.getNodeType() != Node.ELEMENT_NODE) continue;
            if (child.getNodeName().equals("application")) {
                Element application = null;
                for (Node own = target.getFirstChild(); own != null; own = own.getNextSibling()) {
                    if (own.getNodeName().equals("application")) application = (Element) own;
                }
                if (application == null) target.appendChild(out.importNode(child, true));
                else mergeChildren(out, application, (Element) child);
            } else {
                target.appendChild(out.importNode(child, true));
            }
        }
    }
}
