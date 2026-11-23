package dev.gabkit.glue;

import java.nio.charset.StandardCharsets;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Events from SDK callback threads to the game thread. Callbacks only push a record here; the game thread drains it
 * through a static {@code poll()} of the owning class (a JNI call per frame), so no native code runs on a callback
 * thread and no game state is touched there.
 *
 * A record is UTF-8, fields separated by U+001F (host/src/glue_wire.zig parses it). Fields never contain U+001F:
 * {@link #push} replaces it with a space.
 */
final class GkQueue {
    static final char SEP = '\u001f';
    private static final int MAX_EVENTS = 512;

    private final ConcurrentLinkedQueue<byte[]> queue = new ConcurrentLinkedQueue<>();
    private final AtomicInteger size = new AtomicInteger();

    void push(String... fields) {
        StringBuilder text = new StringBuilder(64);
        for (int i = 0; i < fields.length; i++) {
            if (i != 0) text.append(SEP);
            String field = fields[i] == null ? "" : fields[i];
            text.append(field.indexOf(SEP) >= 0 ? field.replace(SEP, ' ') : field);
        }
        queue.add(text.toString().getBytes(StandardCharsets.UTF_8));
        // A game that never drains must not grow the heap; the store redelivers anything that mattered.
        if (size.incrementAndGet() > MAX_EVENTS && queue.poll() != null) size.decrementAndGet();
    }

    /** The next record, or null. */
    byte[] poll() {
        byte[] record = queue.poll();
        if (record != null) size.decrementAndGet();
        return record;
    }
}
