import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.file.FileAlreadyExistsException;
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
