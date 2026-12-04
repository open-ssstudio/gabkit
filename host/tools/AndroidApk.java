import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.file.FileAlreadyExistsException;
import java.nio.channels.FileChannel;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.util.LinkedHashMap;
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
            case "remove-tree" -> removeTree(Path.of(args[1]));
            case "check-assets" -> checkAssets(Path.of(args[1]));
            case "debug-key" -> debugKey(Path.of(args[1]), args[2]);
            case "gradle" -> GradleBuild.run(Arrays.copyOfRange(args, 1, args.length));
            case "merge-manifests" -> GradleBuild.mergeCommand(Arrays.copyOfRange(args, 1, args.length));
            default -> throw new IllegalArgumentException("Unknown APK tool action: " + args[0]);
        }
    }

    private static void removeTree(Path root) throws IOException {
        if (Files.notExists(root)) return;
        try (var paths = Files.walk(root)) {
            for (Path path : paths.sorted(Comparator.reverseOrder()).toList()) Files.delete(path);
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
            int libs = Integer.parseInt(args[4]);
            int next = 5;
            for (int i = 0; i < libs; i++, next += 2) {
                addFile(zip, Path.of(args[next + 1]), "lib/" + args[next] + "/libmain.so", true);
            }
            if (args.length > next) {
                var extensions = Arrays.stream(args, next + 1, args.length)
                    .map(type -> type.toLowerCase(Locale.ROOT)).collect(Collectors.toSet());
                addAssets(zip, Path.of(args[next]).resolve("assets"), extensions);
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

/** The opt-in Gradle packaging path (host/android_gradle.zig): sync the generated project, run Gradle, copy the outputs.
 *  Gradle builds unsigned; the Zig build signs the APK and the AAB, so no key or password reaches this process. */
final class GradleBuild {
    private static final Set<String> KEEP = Set.of(".gradle", "build", ".kotlin", "local.properties", "app/build", "app/.cxx");

    static void run(String[] args) throws IOException, InterruptedException {
        var project = Path.of(args[0]).toAbsolutePath();
        var cacheRoot = Path.of(args[1]);
        var sdkRoot = args[2];
        String appId = args[3];
        Path outApk = null, outAab = null, outMapping = null, googleServices = null, outMappingId = null;
        Path uploadMapping = null, uploadMappingId = null;
        boolean offline = false, uploadSymbols = false, crashlyticsMapping = false, dev = false;
        String launcher = null, updateLocks = null;
        for (int i = 4; i < args.length; i++) {
            switch (args[i]) {
                case "--offline" -> offline = true;
                case "--dev" -> dev = true;
                case "--launcher" -> launcher = args[++i];
                case "--update-locks" -> updateLocks = args[++i];
                case "--apk" -> outApk = Path.of(args[++i]);
                case "--aab" -> outAab = Path.of(args[++i]);
                case "--mapping" -> outMapping = Path.of(args[++i]);
                case "--google-services" -> googleServices = Path.of(args[++i]);
                case "--upload-symbols" -> uploadSymbols = true;
                case "--crashlytics-mapping" -> crashlyticsMapping = true;
                case "--mapping-id" -> outMappingId = Path.of(args[++i]);
                case "--upload-mapping" -> {
                    uploadMapping = Path.of(args[++i]);
                    uploadMappingId = Path.of(args[++i]);
                }
                default -> throw new IllegalArgumentException("Unknown gradle option: " + args[i]);
            }
        }

        var base = cacheRoot.resolve("gabkit-gradle");
        Files.createDirectories(base);
        // The dev profile has its own project, Gradle state and lock: a debuggable build never reuses the release one.
        String name = appId + (dev ? "-dev" : "") + (updateLocks != null ? "-update" : "");
        var work = base.resolve(name);
        // One build at a time per application id: the project, Gradle's state and the outputs live in one directory.
        try (var channel = FileChannel.open(base.resolve(name + ".lock"), StandardOpenOption.CREATE, StandardOpenOption.WRITE);
             var lock = channel.lock()) {
            // The symbol upload needs the network whatever the offline setting says.
            var outputs = new Outputs(outApk, outAab, outMapping, outMappingId);
            var upload = uploadSymbols ? new Upload(crashlyticsMapping, uploadMapping, uploadMappingId, DRY_RUN) : null;
            build(project, work, sdkRoot, launcher, upload != null ? DRY_RUN : offline, updateLocks,
                googleServices, crashlyticsMapping, upload, outputs);
        }
    }

    /**
     * The upload step's Gradle plans its tasks with --dry-run, offline, and runs none. Set by GABKIT_GRADLE_DRY_RUN (the
     * test hook of scripts/android-gradle-check.py) or by GABKIT_FIREBASE_DRY_RUN, so a distribution dry run covers the
     * Crashlytics uploads too. A build ignores both: Zig would cache a dry build's missing outputs as that build's result.
     */
    private static final boolean DRY_RUN = System.getenv("GABKIT_GRADLE_DRY_RUN") != null || System.getenv("GABKIT_FIREBASE_DRY_RUN") != null;

    record Outputs(Path apk, Path aab, Path mapping, Path mappingId) {}

    /** The upload step. {@code mapping} and {@code mappingId} are the build's archived R8 mapping and Crashlytics
     *  mapping id: they are put back in place and the inject and R8 tasks are skipped, so the mapping goes up under the
     *  id the APK carries (the inject task makes a new random id on every run). */
    record Upload(boolean crashlyticsMapping, Path mapping, Path mappingId, boolean dryRun) {}

    private static final String MAPPING = "app/build/outputs/mapping/release/mapping.txt";
    /** Where the Crashlytics plugin (3.x) keeps the id it injected (CrashlyticsPlugin.buildFile). */
    private static final String MAPPING_ID = "app/build/crashlytics/release/mappingFileId.txt";
    private static final String MAPPING_ID_RES = "com_google_firebase_crashlytics_mappingfileid.xml";

    /** The running Gradle process, for the cleanup when the tool is stopped. Set under {@code STOP}, with
     *  {@code stopping}, so nothing is copied or started once the shutdown hook has begun. */
    private static volatile Process gradleProcess;
    private static final Object STOP = new Object();
    private static boolean stopping;

    private static void checkNotStopping() throws IOException {
        if (stopping) throw new IOException("stopped");
    }

    private static void build(Path project, Path work, String sdkRoot, String launcher, boolean offline, String updateLocks,
                              Path googleServices, boolean crashlyticsMapping, Upload upload, Outputs outputs)
            throws IOException, InterruptedException {
        // The game's Firebase config lives in the work directory only while Gradle runs: it and the resources the
        // google-services plugin generates from it are deleted afterwards, on success, failure, Ctrl-C or SIGTERM. A
        // copy a killed run (SIGKILL, oomd) left behind is deleted first.
        var configCopy = work.resolve("app/google-services.json");
        var generated = work.resolve("app/build/generated/res/processReleaseGoogleServices");
        Runnable cleanup = () -> {
            stopGradle();
            try {
                Files.deleteIfExists(configCopy);
                deleteTree(generated);
            } catch (IOException e) {
                System.err.println("gabkit-gradle: could not delete the Firebase config copy: " + e);
            }
        };
        cleanup.run();
        sync(project, work);
        var hook = new Thread(() -> {
            synchronized (STOP) {
                stopping = true;
            }
            cleanup.run();
        }, "gabkit-gradle-cleanup");
        Runtime.getRuntime().addShutdownHook(hook);
        try {
            if (googleServices != null) synchronized (STOP) {
                checkNotStopping();
                Files.copy(googleServices, configCopy, StandardCopyOption.REPLACE_EXISTING);
                Files.setPosixFilePermissions(configCopy, PosixFilePermissions.fromString("rw-------"));
            }
            gradle(project, work, sdkRoot, launcher, offline, updateLocks, crashlyticsMapping, upload, outputs);
        } finally {
            cleanup.run();
            try {
                Runtime.getRuntime().removeShutdownHook(hook);
            } catch (IllegalStateException shuttingDown) {
                // The hook is running or has run.
            }
        }
    }

    /** Ends Gradle and everything it started (the launcher's scope, the Gradle JVM, Kotlin and AAPT2 workers). */
    private static void stopGradle() {
        var process = gradleProcess;
        if (process == null || !process.isAlive()) return;
        var tree = process.descendants().toList();
        process.destroy();
        tree.forEach(ProcessHandle::destroy);
        try {
            if (!process.waitFor(5, java.util.concurrent.TimeUnit.SECONDS)) process.destroyForcibly();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        tree.forEach(ProcessHandle::destroyForcibly);
    }

    private static void deleteTree(Path root) throws IOException {
        if (!Files.exists(root)) return;
        try (var paths = Files.walk(root)) {
            for (Path path : paths.sorted(Comparator.reverseOrder()).toList()) Files.delete(path);
        }
    }

    private static void gradle(Path project, Path work, String sdkRoot, String launcher, boolean offline, String updateLocks,
                               boolean crashlyticsMapping, Upload upload, Outputs outputs)
            throws IOException, InterruptedException {
        mergeManifests(project.resolve("fragments"), work.resolve("app/src/release/AndroidManifest.xml"));
        Files.writeString(work.resolve("local.properties"), "sdk.dir=" + sdkRoot.replace("\\", "\\\\") + "\n");
        Files.setPosixFilePermissions(work.resolve("gradlew"), PosixFilePermissions.fromString("rwxr-xr-x"));

        var command = new ArrayList<String>();
        if (launcher != null) command.add(launcher);
        command.add("./gradlew");
        command.add("--console=plain");
        if (upload != null) {
            if (upload.crashlyticsMapping()) {
                if (upload.mapping() == null || upload.mappingId() == null) {
                    throw new IllegalArgumentException("--upload-symbols with R8 needs --upload-mapping MAPPING ID");
                }
                // The archived pair goes back in place; neither task that would replace it runs.
                Files.createDirectories(work.resolve(MAPPING).getParent());
                Files.copy(upload.mapping(), work.resolve(MAPPING), StandardCopyOption.REPLACE_EXISTING);
                Files.createDirectories(work.resolve(MAPPING_ID).getParent());
                Files.copy(upload.mappingId(), work.resolve(MAPPING_ID), StandardCopyOption.REPLACE_EXISTING);
                // The mapping goes up before the symbols (GKIT-71): the order the distribute route and its check expect.
                command.add(":app:uploadCrashlyticsMappingFileRelease");
            }
            command.add(":app:uploadCrashlyticsSymbolFileRelease");
            if (upload.crashlyticsMapping()) {
                command.addAll(List.of("-x", ":app:injectCrashlyticsMappingFileIdRelease", "-x", ":app:minifyReleaseWithR8"));
            }
        } else {
            command.addAll(List.of(":app:assembleRelease", ":app:bundleRelease"));
            // The Crashlytics plugin injects the mapping id into the build and hooks its upload to assemble: a normal
            // build stays offline, the upload step sends it.
            if (crashlyticsMapping) command.addAll(List.of("-x", ":app:uploadCrashlyticsMappingFileRelease"));
        }
        if (launcher == null) command.add("--no-daemon"); // the launcher adds its own limits and --no-daemon
        if (offline) command.add("--offline");
        if (upload != null && upload.dryRun()) command.add("--dry-run");
        if (updateLocks != null) command.addAll(List.of("--write-locks", "--write-verification-metadata", "sha256"));
        // Gradle logs notes on stderr even on success: show its output on stdout, or on stderr when the build fails.
        var builder = new ProcessBuilder(command).directory(work.toFile()).redirectErrorStream(true);
        var env = builder.environment();
        env.put("ANDROID_HOME", sdkRoot);
        env.remove("ANDROID_SDK_ROOT");
        env.put("JAVA_HOME", System.getProperty("java.home")); // the JDK running this tool, not whatever gradlew finds
        Process process;
        synchronized (STOP) {
            checkNotStopping();
            process = builder.start();
            gradleProcess = process;
        }
        byte[] log = process.getInputStream().readAllBytes();
        int status = process.waitFor();
        (status == 0 ? System.out : System.err).write(log);
        // Kept for the checks (scripts/android-gradle-check.py reads which tasks ran). The upload run has its own file, so it
        // cannot overwrite the log of the build whose APK a later cached run still ships.
        Files.createDirectories(work.resolve("build"));
        Files.write(work.resolve(upload != null ? "build/gabkit-gradle-upload.log" : "build/gabkit-gradle.log"), log);
        if (status != 0) throw new IOException("Gradle exited with status " + status);

        if (upload != null) return;
        if (updateLocks != null) {
            var dest = Path.of(updateLocks);
            Files.createDirectories(dest);
            Files.copy(work.resolve("app/gradle.lockfile"), dest.resolve("gradle.lockfile"), StandardCopyOption.REPLACE_EXISTING);
            Files.copy(work.resolve("gradle/verification-metadata.xml"), dest.resolve("verification-metadata.xml"), StandardCopyOption.REPLACE_EXISTING);
            return;
        }
        Files.copy(work.resolve("app/build/outputs/apk/release/app-release-unsigned.apk"), outputs.apk(), StandardCopyOption.REPLACE_EXISTING);
        Files.copy(work.resolve("app/build/outputs/bundle/release/app-release.aab"), outputs.aab(), StandardCopyOption.REPLACE_EXISTING);
        if (outputs.mapping() != null) {
            Files.copy(work.resolve(MAPPING), outputs.mapping(), StandardCopyOption.REPLACE_EXISTING);
        }
        if (outputs.mappingId() != null) archiveMappingId(work, outputs.mappingId());
    }

    /** The id this build injected, as the plugin's text file and as the resource the Firebase CLI takes
     *  ({@code --resource-file}), into {@code dir}; the two must agree. */
    private static void archiveMappingId(Path work, Path dir) throws IOException {
        String id = Files.readString(work.resolve(MAPPING_ID)).strip();
        if (!id.matches("[0-9a-fA-F-]{16,}") || id.matches("[0-]+")) throw new IOException("bad Crashlytics mapping id " + id);
        Path resource;
        try (var paths = Files.walk(work.resolve("app/build/generated"))) {
            var found = paths.filter(p -> p.getFileName().toString().equals(MAPPING_ID_RES)).toList();
            if (found.size() != 1) throw new IOException("expected one " + MAPPING_ID_RES + ", found " + found);
            resource = found.get(0);
        }
        if (!Files.readString(resource).contains(">" + id + "<")) {
            throw new IOException(MAPPING_ID_RES + " does not hold the injected id " + id);
        }
        Files.createDirectories(dir);
        Files.writeString(dir.resolve("mappingFileId.txt"), id + "\n");
        Files.copy(resource, dir.resolve(MAPPING_ID_RES), StandardCopyOption.REPLACE_EXISTING);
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
        if (!files.isEmpty()) mergeFiles(files, overlay);
    }

    /** Test entry: {@code merge-manifests <out> <fragment>...}. */
    static void mergeCommand(String[] args) throws IOException {
        mergeFiles(Arrays.stream(args, 1, args.length).map(Path::of).toList(), Path.of(args[0]));
    }

    private static void mergeFiles(List<Path> files, Path overlay) throws IOException {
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
                mergeInto(out, out.getDocumentElement(), fragment.getDocumentElement(), file.toString());
            }
            declareNamespaces(out.getDocumentElement(), out.getDocumentElement());
            Files.createDirectories(overlay.toAbsolutePath().getParent());
            var transformer = TransformerFactory.newInstance().newTransformer();
            transformer.setOutputProperty(OutputKeys.INDENT, "yes");
            transformer.transform(new DOMSource(out), new StreamResult(overlay.toFile()));
        } catch (IOException failure) {
            throw failure;
        } catch (Exception failure) {
            throw new IOException("Cannot merge manifest fragments: " + failure.getMessage(), failure);
        }
    }

    private static final String ANDROID = "http://schemas.android.com/apk/res/android";
    private static final String XMLNS = "http://www.w3.org/2000/xmlns/";

    /** Declares on the root every prefix an attribute uses (a later fragment's {@code tools:node}, say): elements
     *  imported from another document keep their prefixed attributes but not that document's declarations. */
    private static void declareNamespaces(Element root, Element element) throws IOException {
        var attributes = element.getAttributes();
        for (int i = 0; i < attributes.getLength(); i++) {
            var attribute = (Attr) attributes.item(i);
            String uri = attribute.getNamespaceURI(), prefix = attribute.getPrefix();
            if (uri == null || prefix == null || XMLNS.equals(uri)) continue;
            String have = root.getAttributeNS(XMLNS, prefix);
            if (have.isEmpty()) root.setAttributeNS(XMLNS, "xmlns:" + prefix, uri);
            else if (!have.equals(uri)) {
                throw new IOException("Manifest fragments bind the prefix " + prefix + " to " + have + " and to " + uri);
            }
        }
        for (Node child = element.getFirstChild(); child != null; child = child.getNextSibling()) {
            if (child instanceof Element nested) declareNamespaces(root, nested);
        }
    }

    /** Merge {@code source} into {@code target}: same tag and android:name is one element, identical elements collapse,
     *  conflicting attributes fail. Elements without a name merge only when they are containers or fully identical. */
    private static void mergeInto(Document out, Element target, Element source, String origin) throws IOException {
        var attributes = source.getAttributes();
        // A named component, permission or meta-data is one declaration: an attribute that only one side has
        // (a maxSdkVersion, say) changes what it means, so the sets must match, not be unioned.
        if (named(target) && !target.getNodeName().equals("application")) {
            var have = attributeNames(target);
            var want = attributeNames(source);
            if (!have.equals(want)) {
                throw new IOException("Manifest fragment " + origin + " conflicts on <" + target.getNodeName() + " android:name=\""
                    + target.getAttributeNS(ANDROID, "name") + "\">: attributes " + have + " vs " + want);
            }
        }
        for (int i = 0; i < attributes.getLength(); i++) {
            var attribute = (Attr) attributes.item(i);
            if (attribute.getName().startsWith("xmlns")) continue;
            String have = target.getAttributeNS(attribute.getNamespaceURI(), attribute.getLocalName());
            if (!target.hasAttributeNS(attribute.getNamespaceURI(), attribute.getLocalName())) {
                target.setAttributeNodeNS((Attr) out.importNode(attribute, true));
            } else if (!have.equals(attribute.getValue())) {
                throw new IOException("Manifest fragment " + origin + " conflicts on <" + target.getNodeName() + "> "
                    + attribute.getName() + ": '" + have + "' vs '" + attribute.getValue() + "'");
            }
        }
        var existing = new LinkedHashMap<String, Element>();
        for (Node child = target.getFirstChild(); child != null; child = child.getNextSibling()) {
            if (child instanceof Element element) existing.putIfAbsent(key(element), element);
        }
        for (Node child = source.getFirstChild(); child != null; child = child.getNextSibling()) {
            if (!(child instanceof Element element)) continue;
            String key = key(element);
            Element same = existing.get(key);
            if (same == null) {
                var copy = out.importNode(element, true);
                target.appendChild(copy);
                existing.put(key, (Element) copy);
            } else if (named(element) || element.getNodeName().equals("application") || element.getNodeName().equals("queries")) {
                mergeInto(out, same, element, origin);
            } // an unnamed element with an identical key is a duplicate
        }
    }

    private static Set<String> attributeNames(Element element) {
        var names = new java.util.TreeSet<String>();
        var attributes = element.getAttributes();
        for (int i = 0; i < attributes.getLength(); i++) {
            if (!attributes.item(i).getNodeName().startsWith("xmlns")) names.add(attributes.item(i).getNodeName());
        }
        return names;
    }

    private static boolean named(Element element) {
        return element.hasAttributeNS(ANDROID, "name");
    }

    private static String key(Element element) {
        if (named(element)) return element.getNodeName() + "|" + element.getAttributeNS(ANDROID, "name");
        if (element.getNodeName().equals("application") || element.getNodeName().equals("queries")) return element.getNodeName();
        return canonical(element);
    }

    private static String canonical(Element element) {
        var text = new StringBuilder("<").append(element.getNodeName());
        var attributes = element.getAttributes();
        var names = new java.util.TreeMap<String, String>();
        for (int i = 0; i < attributes.getLength(); i++) names.put(attributes.item(i).getNodeName(), attributes.item(i).getNodeValue());
        names.forEach((name, value) -> text.append(' ').append(name).append("='").append(value).append('\''));
        text.append('>');
        for (Node child = element.getFirstChild(); child != null; child = child.getNextSibling()) {
            if (child instanceof Element nested) text.append(canonical(nested));
        }
        return text.append("</>").toString();
    }
}
