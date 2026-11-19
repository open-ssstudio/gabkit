using System.Text;
using GabKit;

// Host services: ticketed I/O and saves through a rooted runtime, config blobs and LiveApply, formatting, UI policy.
static unsafe partial class Program
{
    static byte[] U(string s) => Encoding.UTF8.GetBytes(s);

    static string Utf8(byte* p, nuint n) => Encoding.UTF8.GetString(p, (int)n);

    // Polls a ticket to completion (jobs run on worker threads).
    static gk_status Wait(gk_runtime* rt, ulong ticket)
    {
        var deadline = DateTime.UtcNow.AddSeconds(10);
        gk_status st;
        while ((st = GabKitNative.gk_io_poll(rt, ticket)) == gk_status.pending && DateTime.UtcNow < deadline)
            Thread.Sleep(1);
        return st;
    }

    static void Services()
    {
        var root = Directory.CreateTempSubdirectory("gabkit-smoke-").FullName;
        try
        {
            RuntimeAndSaves(root);
        }
        finally
        {
            try { Directory.Delete(root, true); } catch (IOException) { }
        }
        Formatting();
        UiPolicy();
    }

    static void RuntimeAndSaves(string root)
    {
        byte[] rootBytes = U(root);
        gk_runtime* rt;
        fixed (byte* rp = rootBytes)
        {
            gk_runtime_options o = new() { struct_size = (uint)sizeof(gk_runtime_options), flags = 0, root_dir = rp, root_dir_len = (nuint)rootBytes.Length };
            rt = GabKitNative.gk_runtime_create(&o);
        }
        Check(rt != null, "runtime with a root directory");

        // A v1-sized options struct (no root) still creates a runtime, but without I/O.
        gk_runtime_options v1 = new() { struct_size = 8, flags = 0 };
        gk_runtime* bare = GabKitNative.gk_runtime_create(&v1);
        ulong dummy;
        Check(bare != null, "v1-sized options create a runtime");
        fixed (byte* p = "x"u8)
            Eq(gk_status.unsupported, GabKitNative.gk_io_begin_read(bare, p, 1, &dummy), "no root dir: I/O is unsupported");
        GabKitNative.gk_runtime_destroy(bare);

        // Plain file through tickets: write, poll, read back, release.
        byte[] path = U("notes/a.txt"), data = U("hello gabkit");
        ulong t;
        fixed (byte* pp = path)
        fixed (byte* dp = data)
        {
            Eq(gk_status.ok, GabKitNative.gk_io_begin_write(rt, pp, (nuint)path.Length, dp, (nuint)data.Length, &t), "begin_write");
            Eq(gk_status.ok, Wait(rt, t), "write ticket completes");
            Eq(gk_status.ok, GabKitNative.gk_io_release(rt, t), "release");
            Eq(gk_status.stale_handle, GabKitNative.gk_io_poll(rt, t), "released ticket is stale");
            Eq(gk_status.stale_handle, GabKitNative.gk_io_release(rt, t), "double release is stale and frees nothing");

            Eq(gk_status.ok, GabKitNative.gk_io_begin_read(rt, pp, (nuint)path.Length, &t), "begin_read");
            Eq(gk_status.ok, Wait(rt, t), "read ticket completes");
            nuint total;
            Eq(gk_status.ok, GabKitNative.gk_io_result_read(rt, t, null, 0, &total), "result size query");
            Eq((nuint)data.Length, total, "result size");
            byte* rb = stackalloc byte[64];
            Eq(gk_status.ok, GabKitNative.gk_io_result_read(rt, t, rb, 64, &total), "result read");
            Eq("hello gabkit", Utf8(rb, total), "file content round trip");
            Eq(gk_status.ok, GabKitNative.gk_io_result_read(rt, t, rb, 64, &total), "result stays readable until release");
            Eq(gk_status.ok, GabKitNative.gk_io_result_read(rt, t, null, 64, &total), "a null buffer counts as length 0 whatever len says");
            Eq((nuint)data.Length, total, "size with a null buffer");
            gk_save_info wrong;
            Eq(gk_status.invalid_argument, GabKitNative.gk_save_load_result(rt, t, rb, 64, &wrong), "a raw ticket is not a save load");
            Eq(gk_status.ok, GabKitNative.gk_io_release(rt, t), "release read ticket");
        }
        fixed (byte* mp = "missing"u8)
        {
            GabKitNative.gk_io_begin_read(rt, mp, 7, &t);
            Eq(gk_status.not_found, Wait(rt, t), "missing file fails the ticket with not_found");
            GabKitNative.gk_io_release(rt, t);
            Eq(gk_status.stale_handle, GabKitNative.gk_io_cancel(rt, 0xdeadbeefUL << 8), "cancel of an unknown ticket is stale");
        }

        // Saves: ticketed write then ticketed load through the runtime, plus the blocking calls.
        byte[] slot = U("profile"), env = U("{\"schemaVersion\":1,\"build\":\"smoke\",\"writtenAt\":1,\"modules\":{\"counter\":{\"version\":1,\"data\":{\"n\":7}}}}");
        fixed (byte* sp = slot)
        fixed (byte* ep = env)
        {
            Eq(gk_status.ok, GabKitNative.gk_save_begin_write(rt, sp, (nuint)slot.Length, ep, (nuint)env.Length, &t), "save begin_write");
            // Busy slots (pending) are covered deterministically by the Zig tests: from here a job's end is a race.
            Eq(gk_status.invalid_argument, GabKitNative.gk_save_begin_write(rt, sp, (nuint)slot.Length, ep, (nuint)env.Length, null), "null out_ticket is refused");
            Eq(gk_status.ok, Wait(rt, t), "save write completes");
            GabKitNative.gk_io_release(rt, t);

            Eq(gk_status.ok, GabKitNative.gk_save_begin_load(rt, sp, (nuint)slot.Length, &t), "save begin_load");
            Eq(gk_status.ok, Wait(rt, t), "save load completes");
            gk_save_info info;
            Eq(gk_status.ok, GabKitNative.gk_save_load_result(rt, t, null, 0, &info), "load size query");
            Eq((ulong)env.Length, info.size, "envelope size");
            Eq(gk_save_source.primary, info.source, "load source is primary");
            Eq(0u, info.quarantined, "nothing quarantined");
            byte[] back = new byte[(int)info.size];
            fixed (byte* bp = back)
                Eq(gk_status.ok, GabKitNative.gk_save_load_result(rt, t, bp, (nuint)back.Length, &info), "load result read");
            Eq(Encoding.UTF8.GetString(env), Encoding.UTF8.GetString(back), "saved envelope loads back byte for byte");
            byte* hb = stackalloc byte[8];
            nuint htotal;
            Eq(gk_status.invalid_argument, GabKitNative.gk_io_result_read(rt, t, hb, 8, &htotal), "a save load ticket is not a raw ticket");
            Eq(gk_status.ok, GabKitNative.gk_save_load_result(rt, t, null, 4096, &info), "save load with a null buffer");
            GabKitNative.gk_io_release(rt, t);

            // Second write rotates the first to .bak; the blocking read sees the newest.
            Eq(gk_status.ok, GabKitNative.gk_save_write(rt, sp, (nuint)slot.Length, ep, (nuint)env.Length), "blocking save");
            byte* rb = stackalloc byte[256];
            Eq(gk_status.ok, GabKitNative.gk_save_read(rt, sp, (nuint)slot.Length, rb, 256, &info), "blocking load");
            Eq((ulong)env.Length, info.size, "blocking load size");
            Check(File.Exists(Path.Combine(root, "saves", "profile.json.bak")) || Directory.GetFiles(Path.Combine(root, "saves")).Length >= 2, "backup rotation left a second file");

            // Corrupt the primary: the load falls back to the backup and reports the quarantine.
            foreach (var f in Directory.GetFiles(Path.Combine(root, "saves"), "profile*"))
                if (!f.EndsWith(".bak")) File.WriteAllText(f, "not json");
            Eq(gk_status.ok, GabKitNative.gk_save_read(rt, sp, (nuint)slot.Length, rb, 256, &info), "load recovers from a corrupt primary");
            Eq(gk_save_source.backup, info.source, "recovered from the backup");
            Check(info.quarantined >= 1, "corrupt primary is reported as quarantined");

            Eq(gk_status.ok, GabKitNative.gk_save_begin_delete(rt, sp, (nuint)slot.Length, &t), "save begin_delete");
            Eq(gk_status.ok, Wait(rt, t), "save delete completes");
            GabKitNative.gk_io_release(rt, t);
            Eq(gk_status.not_found, GabKitNative.gk_save_delete(rt, sp, (nuint)slot.Length), "deleting twice reports not_found");
        }
        fixed (byte* bad = "../x"u8)
        fixed (byte* ep = env)
            Eq(gk_status.invalid_argument, GabKitNative.gk_save_write(rt, bad, 4, ep, (nuint)env.Length), "slot names cannot escape");

        Config(rt);
        GabKitNative.gk_runtime_destroy(rt);
    }

    // The smallest valid table blob: a 48-byte header, no tables. The content version is XXH3-64 (seed 0) of bytes[16..].
    static byte[] MakeBlob(ulong schemaId)
    {
        const ushort ConfigBlobFormatVersion = 2;
        var b = new byte[48];
        "GKCB"u8.CopyTo(b);
        BitConverter.TryWriteBytes(b.AsSpan(4), ConfigBlobFormatVersion);
        BitConverter.TryWriteBytes(b.AsSpan(6), (ushort)48);
        BitConverter.TryWriteBytes(b.AsSpan(16), schemaId);
        BitConverter.TryWriteBytes(b.AsSpan(24), 48u);
        BitConverter.TryWriteBytes(b.AsSpan(32), 48u);
        BitConverter.TryWriteBytes(b.AsSpan(36), 48u);
        fixed (byte* p = b)
            BitConverter.TryWriteBytes(b.AsSpan(8), GabKitNative.gk_xxh3_64(p + 16, 32, 0));
        return b;
    }

    static void Config(gk_runtime* rt)
    {
        byte[] units = MakeBlob(77), other = MakeBlob(78);
        fixed (byte* up = units)
        fixed (byte* op = other)
        {
            Eq(gk_status.ok, GabKitNative.gk_config_validate(rt, up, (nuint)units.Length), "config validate");
            gk_config_info info;
            Eq(gk_status.ok, GabKitNative.gk_config_peek(rt, up, (nuint)units.Length, &info), "config peek");
            Eq(77UL, info.schema_id, "peek schema id");
            Eq(gk_config_kind.table, info.kind, "peek kind");
            Eq(BitConverter.ToUInt64(units, 8), info.content_version, "peek content version is the header hash");
            units[20] ^= 1;
            Eq(gk_status.corrupt_data, GabKitNative.gk_config_validate(rt, up, (nuint)units.Length), "a flipped byte fails the content hash");
            units[20] ^= 1;

            ulong reg;
            Eq(gk_status.ok, GabKitNative.gk_config_registry_create(rt, &reg), "config registry");
            Check(reg != 0, "registry handle is non-zero");
            fixed (byte* name = "units"u8)
            {
                ulong agg;
                Eq(gk_status.ok, GabKitNative.gk_config_aggregate_version(rt, reg, &agg), "aggregate version");
                Eq(0UL, agg, "empty registry fingerprint is 0");
                Eq(gk_status.ok, GabKitNative.gk_config_register(rt, reg, name, 5, up, (nuint)units.Length), "register blob");
                Eq(gk_status.already_exists, GabKitNative.gk_config_register(rt, reg, name, 5, up, (nuint)units.Length), "duplicate name");
                ulong ver;
                Eq(gk_status.ok, GabKitNative.gk_config_version(rt, reg, name, 5, &ver), "registry version");
                Eq(info.content_version, ver, "registry version equals the blob's");
                GabKitNative.gk_config_aggregate_version(rt, reg, &agg);
                Check(agg != 0, "aggregate version is non-zero");

                // LiveApply: frame encode/parse round trip, decision, reply text.
                byte* h = stackalloc byte[32];
                gk_live_decision d;
                GabKitNative.gk_live_sha256(rt, op, (nuint)other.Length, h);
                Eq(gk_status.ok, GabKitNative.gk_live_evaluate(rt, reg, name, 5, h, op, (nuint)other.Length, &d), "evaluate");
                Eq(gk_live_decision.reject_schema_mismatch, d, "candidate with another schema is rejected");
                GabKitNative.gk_live_sha256(rt, up, (nuint)units.Length, h);
                Eq(gk_status.ok, GabKitNative.gk_live_apply(rt, reg, name, 5, h, up, (nuint)units.Length, &d), "apply");
                Eq(gk_live_decision.ack, d, "same blob is acked");
                byte* frame = stackalloc byte[128];
                nuint fl;
                Eq(gk_status.ok, GabKitNative.gk_live_encode_frame(rt, name, 5, h, frame, 128, &fl), "encode frame");
                nuint end;
                Eq(gk_status.ok, GabKitNative.gk_live_frame_end(frame, fl, &end), "frame end");
                Eq(gk_status.pending, GabKitNative.gk_live_frame_end(frame, fl - 1, &end), "partial frame needs more input");
                gk_live_frame pf;
                Eq(gk_status.ok, GabKitNative.gk_live_parse_frame(rt, frame, fl, &pf), "parse frame");
                Eq("units", Utf8(frame + pf.id_offset, pf.id_len), "frame id");
                Eq(h[5], pf.sha256[5], "frame hash byte");
                byte* reply = stackalloc byte[32];
                nuint rl;
                Eq(gk_status.ok, GabKitNative.gk_live_reply(rt, (uint)gk_live_decision.reject_hash_mismatch, reply, 32, &rl), "reply");
                Eq("reject\thash_mismatch\n", Utf8(reply, rl), "reply text");
                Eq(gk_status.invalid_argument, GabKitNative.gk_live_reply(rt, 77, reply, 32, &rl), "an unknown decision value is refused");
                Eq(gk_status.invalid_argument, GabKitNative.gk_live_reply(rt, 0xFFFFFFFFu, null, 64, &rl), "garbage decision with a null buffer is refused");
                Eq(gk_status.ok, GabKitNative.gk_live_reply(rt, 0, null, 64, &rl), "a null buffer counts as length 0");
                Eq((nuint)4, rl, "ack reply length");
                GabKitNative.gk_config_suspend(rt, reg);
                GabKitNative.gk_live_evaluate(rt, reg, name, 5, h, up, (nuint)units.Length, &d);
                Eq(gk_live_decision.reject_suspended, d, "suspended registry rejects");
                GabKitNative.gk_config_resume(rt, reg);
            }
            Eq(gk_status.ok, GabKitNative.gk_config_registry_destroy(rt, reg), "registry destroy");
            Eq(gk_status.stale_handle, GabKitNative.gk_config_registry_destroy(rt, reg), "double destroy is stale");
            ulong gone;
            fixed (byte* gn = "units"u8)
                Eq(gk_status.stale_handle, GabKitNative.gk_config_version(rt, reg, gn, 5, &gone), "destroyed registry is stale");
        }
    }

    static string Fmt(Func<nuint, byte[], nuint> call)
    {
        var buf = new byte[48];
        nuint n = call(48, buf);
        return Encoding.UTF8.GetString(buf, 0, (int)n);
    }

    static void Formatting()
    {
        Eq("1.5K", Fmt((l, b) => { fixed (byte* p = b) return GabKitNative.gk_bignum_format_u64(1500, 2, 1, p, l); }), "bignum 1500");
        Eq("999.99K", Fmt((l, b) => { fixed (byte* p = b) return GabKitNative.gk_bignum_format_u64(999_999, 2, 0, p, l); }), "bignum truncates, never rounds");
        Eq("-2.5M", Fmt((l, b) => { fixed (byte* p = b) return GabKitNative.gk_bignum_format_i64(-2_500_000, 2, 1, p, l); }), "bignum negative");
        Eq("1aa", Fmt((l, b) => { fixed (byte* p = b) return GabKitNative.gk_bignum_format_f64(1e15, 2, 1, p, l); }), "bignum two-letter suffix");
        Eq("3d 4h", Fmt((l, b) => { fixed (byte* p = b) return GabKitNative.gk_duration_format(3 * 86400 + 4 * 3600 + 59, p, l); }), "duration");
        byte* two = stackalloc byte[2];
        Eq((nuint)4, GabKitNative.gk_bignum_format_u64(1500, 2, 1, two, 2), "truncated format returns the full length");

        gk_game_version a, b2;
        fixed (byte* p = "1.2.3"u8) Eq(gk_status.ok, GabKitNative.gk_game_version_parse(null, p, 5, &a), "parse 1.2.3");
        fixed (byte* p = "1.10.0"u8) Eq(gk_status.ok, GabKitNative.gk_game_version_parse(null, p, 6, &b2), "parse 1.10.0");
        int cmp;
        Eq(gk_status.ok, GabKitNative.gk_game_version_compare(&a, &b2, &cmp), "compare ok");
        Eq(-1, cmp, "1.2.3 < 1.10.0");
        Eq(gk_status.ok, GabKitNative.gk_game_version_compare(&b2, &a, &cmp), "compare ok");
        Eq(1, cmp, "1.10.0 > 1.2.3");
        Eq(gk_status.invalid_argument, GabKitNative.gk_game_version_compare(null, &a, &cmp), "null version is refused, not dereferenced");
        var b2copy = b2;
        Eq("1.10.0", Fmt((l, b) => { var v = b2copy; fixed (byte* p = b) return GabKitNative.gk_game_version_format(&v, p, l); }), "version format");
        gk_game_version bad;
        fixed (byte* p = "1.2"u8) Eq(gk_status.invalid_argument, GabKitNative.gk_game_version_parse(null, p, 3, &bad), "incomplete version is invalid");
    }

    static void UiPolicy()
    {
        gk_runtime* rt = GabKitNative.gk_runtime_create(null);

        Check(Math.Abs(GabKitNative.gk_ease_evaluate(5, 0.5f) - 0.25f) < 1e-6f, "ease in_quad(0.5) = 0.25");
        Check(Math.Abs(GabKitNative.gk_volume_to_db01(0f) - -80f) < 1e-5f, "volume 0 is -80 dB");
        Check(Math.Abs(GabKitNative.gk_db_to_volume01(0f) - 1f) < 1e-5f, "0 dB is volume 1");

        gk_rect screen = new() { x = 0, y = 100, width = 1000, height = 1800 };
        gk_safe_area_result sa;
        Eq(gk_status.ok, GabKitNative.gk_safe_area_normalize(&screen, 1000, 2000, 1, 1, &sa), "safe area normalize");
        Eq((byte)1, sa.apply, "safe area applies");
        Check(Math.Abs(sa.anchors.min_y - 0.05f) < 1e-6f, "safe area anchor min_y");

        gk_vec2 anchor = new() { x = 1, y = 1 };
        gk_ivec2 dir;
        Eq(gk_status.ok, GabKitNative.gk_tooltip_direction(&anchor, 0.5f, &dir), "tooltip direction");
        Eq(1, dir.x, "tooltip direction x");

        // Input tracker: a quick short press is a tap, a still long press reports long_press.
        gk_input_config cfg = new() { max_tap_distance = 10, max_tap_time = 0.3f, min_swipe_distance = 50, max_swipe_time = 0.5f, move_threshold = 4, long_press_time = 0.6f };
        ulong tr;
        Eq(gk_status.ok, GabKitNative.gk_input_tracker_create(rt, &cfg, &tr), "tracker create");
        gk_vec2 p0 = new() { x = 0, y = 0 }, p1 = new() { x = 1, y = 0 };
        gk_input_snapshot snap;
        GabKitNative.gk_input_tracker_down(rt, tr, &p0, 0f, 0);
        GabKitNative.gk_input_tracker_up(rt, tr, &p1, 0.1f, &snap);
        Eq(gk_input_type.tap, snap.type, "quick press is a tap");
        GabKitNative.gk_input_tracker_down(rt, tr, &p0, 1f, 0);
        byte fired;
        Eq(gk_status.ok, GabKitNative.gk_input_tracker_poll_long_press(rt, tr, 1.7f, &fired), "poll long press");
        Eq((byte)1, fired, "long press fires");
        GabKitNative.gk_input_tracker_up(rt, tr, &p0, 1.8f, &snap);
        Eq(gk_input_type.long_press, snap.type, "still long press ends as long_press");

        // Handles are generational: wrong kind, destroyed and double-destroyed handles are stale.
        ulong btn;
        Eq(gk_status.ok, GabKitNative.gk_button_create(rt, 1, 0.1f, 0.5f, 0.3f, 0.5f, &btn), "button create");
        float prog;
        Eq(gk_status.stale_handle, GabKitNative.gk_button_progress(rt, tr, &prog), "a tracker handle is not a button");
        Eq(gk_status.ok, GabKitNative.gk_button_progress(rt, btn, &prog), "button progress");
        Eq(gk_status.stale_handle, GabKitNative.gk_input_tracker_destroy(rt, btn), "destroying with the wrong kind is stale");
        Eq(gk_status.ok, GabKitNative.gk_input_tracker_destroy(rt, tr), "tracker destroy");
        Eq(gk_status.stale_handle, GabKitNative.gk_input_tracker_destroy(rt, tr), "double destroy is stale");
        Eq(gk_status.stale_handle, GabKitNative.gk_input_tracker_down(rt, tr, &p0, 2f, 0), "destroyed tracker is stale");
        ulong tr2;
        GabKitNative.gk_input_tracker_create(rt, &cfg, &tr2);
        Check(tr2 != tr, "a recycled slot gets a new generation");
        Eq(gk_status.stale_handle, GabKitNative.gk_input_tracker_destroy(rt, tr), "the old value stays dead after reuse");
        Eq(gk_status.stale_handle, GabKitNative.gk_input_tracker_destroy(null, tr2), "null runtime resolves nothing");
        Eq(gk_status.ok, GabKitNative.gk_input_tracker_destroy(rt, tr2), "second tracker destroy");
        // `btn` is left for gk_runtime_destroy to free.

        // Tween: 10 -> 20 over one second.
        ulong tw;
        Eq(gk_status.ok, GabKitNative.gk_tweens_create(rt, &tw), "tweens create");
        gk_tween_params tp = new() { from = 10, to = 20, duration = 1, delay = 0, ease = 1, user = 7 };
        gk_tween_id id;
        Eq(gk_status.ok, GabKitNative.gk_tweens_add(rt, tw, &tp, &id), "tween add");
        gk_tween_event* evs = stackalloc gk_tween_event[4];
        nuint cnt;
        GabKitNative.gk_tweens_tick(rt, tw, 0.25f, evs, 4, &cnt);
        Eq((nuint)0, cnt, "no completion yet");
        float v;
        Eq(gk_status.ok, GabKitNative.gk_tweens_value(rt, tw, &id, &v), "tween value");
        Check(Math.Abs(v - 12.5f) < 1e-5f, "tween at 25% is 12.5");
        GabKitNative.gk_tweens_tick(rt, tw, 1f, evs, 4, &cnt);
        Eq((nuint)1, cnt, "tween completes");
        Eq(7UL, evs[0].user, "completion carries the user token");
        Eq(gk_status.stale_handle, GabKitNative.gk_tweens_value(rt, tw, &id, &v), "finished tween id is stale");
        Eq(gk_status.ok, GabKitNative.gk_tweens_destroy(rt, tw), "tweens destroy");
        Eq(gk_status.stale_handle, GabKitNative.gk_tweens_tick(rt, tw, 1f, evs, 4, &cnt), "destroyed tween set is stale");

        // View navigation driven through its ops, with a host callback for TTL.
        ulong nav;
        Eq(gk_status.ok, GabKitNative.gk_view_nav_create(rt, &TimeType, null, &nav), "view nav create");
        gk_nav_op* ops = stackalloc gk_nav_op[8];
        nuint nops;
        Eq(gk_status.ok, GabKitNative.gk_view_nav_request_switch(rt, nav, 1, 100, 0), "request switch");
        Eq(gk_status.pending, GabKitNative.gk_view_nav_request_switch(rt, nav, 2, 0, 0), "second switch while busy");
        GabKitNative.gk_view_nav_ops(rt, nav, ops, 8, &nops);
        Eq((nuint)1, nops, "load op queued");
        Eq(gk_nav_op_kind.load, ops[0].kind, "first op is a load");
        GabKitNative.gk_view_nav_loaded(rt, nav, 1, 1);
        GabKitNative.gk_view_nav_ops(rt, nav, ops, 8, &nops);
        Eq((nuint)1, nops, "setup op queued");
        Eq(gk_nav_op_kind.setup, ops[0].kind, "then a setup");
        Eq(100UL, ops[0].state, "setup carries the state token");
        GabKitNative.gk_view_nav_step_done(rt, nav, 1);
        GabKitNative.gk_view_nav_ops(rt, nav, ops, 8, &nops);
        GabKitNative.gk_view_nav_transition_done(rt, nav);
        uint cur;
        Eq(gk_status.ok, GabKitNative.gk_view_nav_current(rt, nav, &cur), "current view");
        Eq(1u, cur, "view 1 is current");
        Eq(gk_status.stale_handle, GabKitNative.gk_popup_nav_top(rt, nav, &cur), "a view nav handle is not a popup nav");
        Eq(gk_status.ok, GabKitNative.gk_view_nav_destroy(rt, nav), "view nav destroy");

        // Catmull-Rom path through (0,0,0) -> (10,0,0) -> (20,10,0).
        gk_vec3 start = default;
        gk_vec3* pts = stackalloc gk_vec3[2];
        pts[0] = new() { x = 10, y = 0, z = 0 };
        pts[1] = new() { x = 20, y = 10, z = 0 };
        ulong path;
        Eq(gk_status.ok, GabKitNative.gk_path_create(rt, &start, pts, 2, &path), "path create");
        nuint pcount;
        GabKitNative.gk_path_point_count(rt, path, &pcount);
        Eq((nuint)3, pcount, "path has three points");
        gk_vec3 end;
        GabKitNative.gk_path_evaluate(rt, path, 1f, &end);
        Check(Math.Abs(end.x - 20f) < 1e-3f, "path ends at the last waypoint");
        Eq(gk_status.ok, GabKitNative.gk_path_destroy(rt, path), "path destroy");
        ulong none;
        Eq(gk_status.invalid_argument, GabKitNative.gk_path_create(rt, &start, pts, 0, &none), "path needs two points");
        Eq(0UL, none, "failed create leaves a zero handle");
        Eq(gk_status.invalid_argument, GabKitNative.gk_path_create(rt, &start, null, 2, &none), "null waypoints with a count are refused");

        // Resource TTL: "immediate" resources (10 ticks) are evicted before "short" ones.
        ulong ttl;
        GabKitNative.gk_ttl_create(rt, null, null, &ttl);
        GabKitNative.gk_ttl_add(rt, ttl, 3, 0);
        GabKitNative.gk_ttl_add(rt, ttl, 4, 1);
        for (int i = 0; i < 10; i++) GabKitNative.gk_ttl_update(rt, ttl, 0, 0);
        uint* keys = stackalloc uint[4];
        nuint nk;
        GabKitNative.gk_ttl_take_released(rt, ttl, keys, 4, &nk);
        Eq((nuint)1, nk, "one key evicted after 10 ticks");
        Eq(3u, keys[0], "the immediate key went first");
        GabKitNative.gk_ttl_destroy(rt, ttl);

        // A managed callback is invoked from inside the library (stop_reserve asks it for the key's time type).
        int before = timeTypeCalls;
        ulong ttl2;
        GabKitNative.gk_ttl_create(rt, &TimeType, null, &ttl2);
        GabKitNative.gk_ttl_add(rt, ttl2, 5, 1);
        GabKitNative.gk_ttl_reserve(rt, ttl2, 5);
        GabKitNative.gk_ttl_stop_reserve(rt, ttl2, 5);
        Eq(1, timeTypeCalls - before, "host time-type callback was called once by stop_reserve");
        GabKitNative.gk_ttl_destroy(rt, ttl2);

        // A callback that calls back into GabKit for its own handle (or destroys the runtime) gets `pending`.
        ulong ttl3;
        reRt = rt;
        GabKitNative.gk_ttl_create(rt, &ReenterTimeType, null, &ttl3);
        reTtl = ttl3;
        GabKitNative.gk_ttl_add(rt, ttl3, 6, 1);
        GabKitNative.gk_ttl_stop_reserve(rt, ttl3, 6);
        Eq(gk_status.pending, reAdd, "callback re-entering gk_ttl_add is refused");
        Eq(gk_status.pending, reDestroy, "callback destroying its own handle is refused");
        Eq(gk_status.ok, GabKitNative.gk_ttl_destroy(rt, ttl3), "handle survived the callback and still destroys");

        // Asset cache, with a null buffer for the released list.
        ulong cache;
        Eq(gk_status.ok, GabKitNative.gk_asset_cache_create(rt, &cache), "asset cache create");
        fixed (byte* ka = "a"u8)
        fixed (byte* lbl = "lvl"u8)
        {
            GabKitNative.gk_asset_cache_increase(rt, cache, ka, 1);
            GabKitNative.gk_asset_cache_add_label(rt, cache, lbl, 3, ka, 1);
            byte removed;
            GabKitNative.gk_asset_cache_release_label(rt, cache, lbl, 3, &removed);
            nuint relLen;
            Eq(gk_status.ok, GabKitNative.gk_asset_cache_released(rt, cache, null, 64, &relLen), "released list with a null buffer");
            Eq((nuint)1, relLen, "released list length");
        }
        // gk_runtime_destroy frees the cache and the button, which are still live.

        GabKitNative.gk_runtime_destroy(rt);
    }

    static int timeTypeCalls;
    static gk_runtime* reRt;
    static ulong reTtl;
    static gk_status reAdd, reDestroy;

    [System.Runtime.InteropServices.UnmanagedCallersOnly(CallConvs = new[] { typeof(System.Runtime.CompilerServices.CallConvCdecl) })]
    static byte ReenterTimeType(void* user, uint key)
    {
        reAdd = GabKitNative.gk_ttl_add(reRt, reTtl, 99, 1);
        reDestroy = GabKitNative.gk_ttl_destroy(reRt, reTtl);
        GabKitNative.gk_runtime_destroy(reRt); // ignored inside a callback
        return 1;
    }

    [System.Runtime.InteropServices.UnmanagedCallersOnly(CallConvs = new[] { typeof(System.Runtime.CompilerServices.CallConvCdecl) })]
    static byte TimeType(void* user, uint key)
    {
        timeTypeCalls++;
        return 1;
    }
}
