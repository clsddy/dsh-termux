#!/usr/bin/env python3
"""Extract the embedded Python patch blocks from install.sh and exercise them.

These blocks are the *actual* runtime patches that install.sh applies to the
installed npm packages, not copies: the test reads them back out of install.sh
and runs them verbatim.  For every block a synthetic source file is written that
contains only the upstream anchor region, shaped exactly like the clean
0.2.2-rc.5 tarballs (same tabs, comments and surrounding statements), so a
patch that silently stops matching shows up here instead of on a device.

Every block gets:
  * correctness assertions (idempotency marker + the key new statements),
  * a second run that must leave the file byte-identical (the install script
    gates re-runs with `grep -q <marker>`, so the six new compat blocks are
    expected to abort on the now-missing anchor without writing anything),
  * `node --check` for the patched JS (synthetic files use .mjs so ESM parses
    on every supported Node version).

The three no-clobber fallbacks (attachment object publication, fs-local
createIfAbsent, session current pointer) are additionally *executed* under Node
with fake fs dependencies that throw EACCES/EPERM/EEXIST/EXDEV, so the tests
prove the fallback branch is really taken rather than grepping for it.  fsync
and the ripgrep PATH fallback get the same treatment because their whole point
is behaviour on error paths.

Run: python3 .github/test-patches.py
"""
import ast
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap

ROOT = pathlib.Path(__file__).resolve().parent.parent
INSTALL = ROOT / "install.sh"
EXPECTED_BLOCKS = 10
NODE = shutil.which("node") or shutil.which("node.exe")

errors = []
passed = []


# ---------------------------------------------------------------------------
# tiny assertion / process helpers
# ---------------------------------------------------------------------------
def expect(condition, message):
    if not condition:
        raise AssertionError(message)


def expect_in(text, needle, what):
    expect(needle in text, f"missing {what}: {needle!r}")


def expect_not_in(text, needle, what):
    expect(needle not in text, f"unexpected {what}: {needle!r}")


def expect_re(text, pattern, what):
    expect(re.search(pattern, text) is not None, f"missing {what}: pattern {pattern!r}")


def js(text):
    """Convert 4-space indentation (readable in this Python file) to tabs.

    Upstream package sources are tab-indented and the install.sh anchors are
    exact, so the synthetic sources must use tabs too.
    """
    text = textwrap.dedent(text).strip("\n")
    lines = []
    for line in text.split("\n"):
        stripped = line.lstrip(" ")
        indent = len(line) - len(stripped)
        if stripped and indent % 4 != 0:
            raise AssertionError(f"synthetic JS indent is not a multiple of 4 spaces: {line!r}")
        lines.append("\t" * (indent // 4) + stripped)
    return "\n".join(lines) + "\n"


def run_block(code, path):
    return subprocess.run(
        [sys.executable, "-", str(path)],
        input=code,
        text=True,
        capture_output=True,
        timeout=120,
    )


def run_node(script, cwd, args=(), env=None):
    if NODE is None:
        raise AssertionError("node executable not found; node --check and behaviour runs are required")
    return subprocess.run(
        [NODE, str(script), *args],
        cwd=str(cwd),
        env=env,
        text=True,
        capture_output=True,
        timeout=120,
    )


def check_node_syntax(path):
    if NODE is None:
        raise AssertionError("node executable not found; node --check is required")
    r = subprocess.run([NODE, "--check", str(path)], text=True, capture_output=True, timeout=120)
    if r.returncode != 0:
        raise AssertionError(f"node --check failed for {path.name}: {r.stderr.strip()}")


def make_sim_dir(root, name):
    d = root / name
    d.mkdir(parents=True, exist_ok=True)
    return d


def write_file(directory, name, content):
    p = directory / name
    p.write_text(content, encoding="utf-8")
    return p


def apply_block(block, path, label, allow_anchor_abort_on_rerun=True):
    """Patch `path` with the real install.sh block, then prove re-running is safe."""
    before = path.read_text(encoding="utf-8")
    r = run_block(block, path)
    if r.returncode != 0:
        raise AssertionError(
            f"{label}: patch block failed (rc={r.returncode}): "
            f"{(r.stderr or r.stdout).strip()}"
        )
    after = path.read_text(encoding="utf-8")
    expect(after != before, f"{label}: patch block did not modify the source")
    with open(path, "rb") as fh:
        first_bytes = fh.read()
    second = run_block(block, path)
    with open(path, "rb") as fh:
        second_bytes = fh.read()
    expect(second_bytes == first_bytes, f"{label}: re-running the block changed the file (not idempotent)")
    if second.returncode != 0:
        detail = ((second.stderr or "") + (second.stdout or "")).strip()
        if allow_anchor_abort_on_rerun:
            expect("anchor" in detail, f"{label}: re-run failed for a non-anchor reason: {detail}")
        else:
            raise AssertionError(f"{label}: re-run failed (rc={second.returncode}): {detail}")
    return after


def run_sim(name, fn, *args):
    try:
        fn(*args)
    except AssertionError as exc:
        errors.append(f"{name}: {exc}")
    except subprocess.TimeoutExpired:
        errors.append(f"{name}: timed out")
    except Exception as exc:  # harness bug, still report it with the rest
        errors.append(f"{name}: harness error: {type(exc).__name__}: {exc}")
    else:
        passed.append(name)


# ---------------------------------------------------------------------------
# locate the real patch blocks inside install.sh
# ---------------------------------------------------------------------------
src = INSTALL.read_text(encoding="utf-8")
blocks = re.findall(r"<<'PY'\n(.*?)\nPY\n", src, re.S)
if len(blocks) != EXPECTED_BLOCKS:
    sys.exit(f"expected exactly {EXPECTED_BLOCKS} embedded python patch blocks in install.sh, found {len(blocks)}")


def find_block(needle):
    hits = [b for b in blocks if needle in b]
    if len(hits) != 1:
        sys.exit(f"expected exactly 1 embedded python block containing {needle!r}, found {len(hits)}")
    return hits[0]


BLOCKS = {
    "common.gypi": find_block("android_ndk_path%'"),
    "session materialize": find_block("await link(tmp, finalPath)"),
    "flock fallback": find_block("android-flock-fallback"),
    "rename-import": find_block("added rename to"),
    "attachment fsync": find_block("android-eacces-fsync"),
    "attachment object link": find_block("android-link-fallback"),
    "attachment alias link": find_block("android-alias-symlink"),
    "fs-local create": find_block("android-fs-local-fallback"),
    "session current link": find_block("android-session-current-fallback"),
    "ripgrep PATH fallback": find_block("android-rg-path-fallback"),
}
if len({id(b) for b in BLOCKS.values()}) != EXPECTED_BLOCKS:
    sys.exit("embedded python blocks are not all covered by a distinct simulation (duplicate anchor?)")

# The old attachment-local `link(temporary, target)` branch was removed from
# install.sh; the regression that revived it is best caught by asserting the
# compat layer still owns object publication.
if "await link(temporary, target)" in src:
    sys.exit("install.sh still contains the retired attachment link(temporary, target) patch branch")


# ---------------------------------------------------------------------------
# 1. common.gypi -- android_ndk_path insertion
# ---------------------------------------------------------------------------
COMMON_GYPI = """\
{
  'variables': {
    'target_arch%': 'arm64',
    'v8_enable_pointer_compression%': 1,
  },
  'target_defaults': {
    'cflags': [ '-fPIC' ],
  },
}
"""


def sim_common_gypi(block, root):
    d = make_sim_dir(root, "common-gypi")
    p = write_file(d, "common.gypi", COMMON_GYPI)
    r = run_block(block, p)
    expect(r.returncode == 0, f"patch crashed (rc={r.returncode}): {(r.stderr or r.stdout).strip()}")
    s = p.read_text(encoding="utf-8")
    expect(s.count("'android_ndk_path%': '',") == 1, "android_ndk_path not inserted exactly once")
    parsed = ast.literal_eval(s)
    expect(parsed["variables"]["android_ndk_path%"] == "", "android_ndk_path value is not the empty string")
    expect(parsed["variables"]["target_arch%"] == "arm64", "existing variables were not preserved")
    # install.sh guards with `grep -q "android_ndk_path%'"`; the block itself is
    # intentionally not self-idempotent, so no second run is attempted here.


# ---------------------------------------------------------------------------
# 2. session-persistence-jsonl -- materialize link() -> rename()
# ---------------------------------------------------------------------------
SESSION_MATERIALIZE_SOURCE = js("""
    import { link, mkdir, mkdtemp, open, readFile, readdir, realpath, rm, stat, truncate } from "node:fs/promises";

    export class JsonlSessionStore {
        async appendLog(dir, project, id, content) {
            const finalPath = `${dir}/${id}.jsonl`;
            await mkdir(dir, { recursive: true, mode: 448 });
            await this.syncDirPosix(project);
            await this.rejectExistingLog(finalPath, id);
            const tmp = await this.writeSyncedTempFile(finalPath, content);
            let linked = false;
            try {
                await link(tmp, finalPath);
                linked = true;
            } finally {
                /* v8 ignore next -- link failure is the TOCTOU/IO race guarded above; not reachable in test */
                if (!linked) await rm(tmp, { force: true });
            }
            await this.syncDirPosix(dir);
            try {
                await rm(tmp, { force: true });
            } catch {}
        }
    }
""")


def sim_session_materialize(block, root):
    d = make_sim_dir(root, "session-materialize")
    p = write_file(d, "index.mjs", SESSION_MATERIALIZE_SOURCE)
    s = apply_block(block, p, "session materialize")
    expect_in(s, "await rename(tmp, finalPath);", "materialize rename() call")
    expect_not_in(s, "await link(tmp, finalPath);", "materialize link() call")
    expect_in(s, "\tawait this.syncDirPosix(dir);", "durability step after publication")
    check_node_syntax(p)


# ---------------------------------------------------------------------------
# 3. node-addon-system flock -- android fallback
# ---------------------------------------------------------------------------
FLOCK_SOURCE = js("""
    import { getSystemErrorName } from 'node:util';

    export async function tryLockExclusive(fd) {
        if (process.platform === 'linux') return;
        return getSystemErrorName(fd);
    }
""")


def sim_flock(block, root):
    d = make_sim_dir(root, "flock")
    p = write_file(d, "flock.mjs", FLOCK_SOURCE)
    s = apply_block(block, p, "flock fallback", allow_anchor_abort_on_rerun=False)
    expect_in(s, "android-flock-fallback", "flock marker")
    expect_in(s, "async function androidTryLock(fd)", "androidTryLock helper")
    expect_in(s, "process.platform === 'android'", "android platform branch")
    expect_in(s, "import { readlink, stat, open, readFile, unlink } from 'node:fs/promises';",
              "fs/promises import used by the fallback")
    check_node_syntax(p)


# ---------------------------------------------------------------------------
# 4. rename-import completion
# ---------------------------------------------------------------------------
RENAME_IMPORT_SOURCE = js("""
    import { link, mkdir, open } from "node:fs/promises";

    export async function publishAtomically(tmp, finalPath) {
        await rename(tmp, finalPath);
    }
""")

RENAME_IMPORT_DRIVER = js("""
    import { mkdtemp, stat, writeFile } from "node:fs/promises";
    import { tmpdir } from "node:os";
    import { join } from "node:path";
    import { publishAtomically } from "./subject.mjs";

    const dir = await mkdtemp(join(tmpdir(), "dsh-rename-import-"));
    const from = join(dir, "from");
    const to = join(dir, "to");
    await writeFile(from, "payload");
    await publishAtomically(from, to);
    const info = await stat(to);
    if (!info.isFile()) throw new Error("rename from the patched import did not publish the file");
    console.log("rename-import runtime ok");
""")


def sim_rename_import(block, root):
    d = make_sim_dir(root, "rename-import")
    p = write_file(d, "subject.mjs", RENAME_IMPORT_SOURCE)
    s = apply_block(block, p, "rename-import", allow_anchor_abort_on_rerun=False)
    expect_re(s, r'import \{[^}]*\brename\b[^}]*\} from "node:fs/promises";',
              "rename added to the fs/promises import")
    expect_in(s, 'import { link, mkdir, open, rename } from "node:fs/promises";', "normalized import line")
    check_node_syntax(p)
    driver = write_file(d, "driver.mjs", RENAME_IMPORT_DRIVER)
    r = run_node(driver, d)
    expect(r.returncode == 0, f"patched import is not usable at runtime: {(r.stderr or r.stdout).strip()}")


# ---------------------------------------------------------------------------
# 5. attachment-local -- directory fsync EACCES gate
# ---------------------------------------------------------------------------
FSYNC_SOURCE = js("""
    import { constants } from "node:fs";
    import { open } from "./deps.mjs";

    /**
    * Make a directory's entries durable (fsync on a read-only directory handle).
    */
    async function syncDirectory(path) {
        /* v8 ignore next -- Windows cannot open directory handles; NTFS metadata journaling owns entry durability there. */
        if (process.platform === "win32") return;
        const handle = await open(path, constants.O_RDONLY);
        try {
            await handle.sync();
        } finally {
            await handle.close();
        }
    }

    export { syncDirectory };
""")

FSYNC_DEPS = js("""
    export const hooks = {};
    export const calls = [];

    export function open(...args) {
        calls.push(args);
        return hooks.open(...args);
    }
""")

FSYNC_DRIVER = js("""
    import assert from "node:assert/strict";
    import { calls, hooks } from "./deps.mjs";
    import { syncDirectory } from "./subject.mjs";

    function reset() {
        calls.length = 0;
    }
    function codeError(code) {
        const error = new Error(code + ": mocked fs error");
        error.code = code;
        return error;
    }

    const warns = [];
    const originalWarn = console.warn;
    console.warn = (...args) => {
        warns.push(args);
    };

    // 1. EACCES on the directory handle: an unprivileged-app ancestor directory is
    //    not ours to fsync -- skip silently instead of failing the whole write.
    reset();
    warns.length = 0;
    hooks.open = async () => {
        throw codeError("EACCES");
    };
    await syncDirectory("/data/data/com.termux/files/home/dsh");
    assert.deepEqual(warns, [], "EACCES must be swallowed silently");

    // 2. EPERM must NOT be swallowed: warn and rethrow so real SELinux/ACL
    //    misconfiguration stays visible.
    reset();
    warns.length = 0;
    hooks.open = async () => {
        throw codeError("EPERM");
    };
    await assert.rejects(() => syncDirectory("/data/data/com.termux/files/home/dsh"),
        (error) => error.code === "EPERM", "EPERM must be rethrown");
    assert.equal(warns.length, 1, "EPERM must produce exactly one console.warn");

    // 3. Any other errno must propagate untouched and silent.
    reset();
    warns.length = 0;
    hooks.open = async () => {
        throw codeError("EIO");
    };
    await assert.rejects(() => syncDirectory("/x"), (error) => error.code === "EIO");
    assert.deepEqual(warns, [], "non-EACCES/EPERM errors must not warn");

    // 4. Success path still syncs and closes the handle.
    reset();
    warns.length = 0;
    let synced = 0;
    let closed = 0;
    hooks.open = async () => ({
        sync: async () => {
            synced += 1;
        },
        close: async () => {
            closed += 1;
        }
    });
    await syncDirectory("/data/data/com.termux/files/home/dsh");
    assert.equal(synced, 1, "successful fsync must call handle.sync()");
    assert.equal(closed, 1, "successful fsync must call handle.close()");

    console.warn = originalWarn;
    console.log("attachment fsync behaviour ok");
""")


def sim_attachment_fsync(block, root):
    d = make_sim_dir(root, "attachment-fsync")
    p = write_file(d, "subject.mjs", FSYNC_SOURCE)
    s = apply_block(block, p, "attachment fsync")
    expect_in(s, "android-eacces-fsync", "fsync marker")
    expect_in(s, 'if (error?.code === "EACCES") return;', "EACCES gate returning early")
    expect_in(s, 'if (error?.code === "EPERM") console.warn(', "EPERM warn")
    expect_in(s, "throw error;", "EPERM/other errno rethrow")
    expect_not_in(s, 'if (error?.code === "EPERM") return;', "EPERM swallowed like EACCES")
    expect_not_in(s, "EPERM\") return", "EPERM returning instead of warning")
    expect_re(s, r'if \(error\?\.code === "EPERM"\) console\.warn\([^\n]*\);\n\s*throw error;',
              "EPERM warn followed by rethrow")
    check_node_syntax(p)


def sim_attachment_fsync_behaviour(block, root):
    d = make_sim_dir(root, "attachment-fsync-behaviour")
    write_file(d, "deps.mjs", FSYNC_DEPS)
    p = write_file(d, "subject.mjs", FSYNC_SOURCE)
    apply_block(block, p, "attachment fsync (behaviour subject)")
    driver = write_file(d, "driver.mjs", FSYNC_DRIVER)
    r = run_node(driver, d)
    expect(r.returncode == 0, f"fsync behaviour failed: {(r.stderr or r.stdout).strip()}")


# ---------------------------------------------------------------------------
# 6. attachment-local -- object publication link() -> rename() only on EACCES
# ---------------------------------------------------------------------------
OBJECT_LINK_SOURCE = js("""
    import { dirname, resolve } from "node:path";
    import {
        AttachmentError,
        chmod,
        digestFile,
        ensureDurableDirectory,
        link,
        removeTemporary,
        rename,
        syncDirectory,
        unlink,
    } from "./deps.mjs";

    async function publishStagedObject(root, target, staged) {
        const parent = dirname(target);
        try {
            await ensureDurableDirectory(parent, staged.boundary);
            try {
                await link(staged.path, target);
            } catch (error) {
                /* v8 ignore next -- Private same-filesystem directories make EEXIST the only recoverable link race. */
                if (!(error instanceof Error && "code" in error && error.code === "EEXIST")) throw error;
                if (await digestFile(target) !== staged.sha256) throw new AttachmentError("Stored attachment failed integrity verification.", "ATTACHMENT_CORRUPT");
            }
            await unlink(staged.path);
            await chmod(target, 256);
            const stop = resolve(root);
            for (let level = parent; level !== stop; level = dirname(level)) {
                await syncDirectory(level);
                if (dirname(level) === level) break;
            }
        } catch (error) {
            await removeTemporary(staged.path);
            if (error instanceof AttachmentError) throw error;
            throw new AttachmentError("Unable to persist attachment.", "ATTACHMENT_WRITE_FAILED", { cause: error });
        }
        return { sha256: staged.sha256 };
    }

    export { publishStagedObject };
""")

OBJECT_LINK_DEPS = js("""
    export const hooks = {};
    export const calls = [];

    function record(name, args) {
        calls.push([name, ...args]);
    }

    export class AttachmentError extends Error {
        constructor(message, code, options) {
            super(message, options);
            this.code = code;
        }
    }

    export async function link(...args) {
        record("link", args);
        return hooks.link(...args);
    }
    export async function rename(...args) {
        record("rename", args);
        return hooks.rename(...args);
    }
    export async function unlink(...args) {
        record("unlink", args);
        return hooks.unlink(...args);
    }
    export async function digestFile(...args) {
        record("digest", args);
        return hooks.digest(...args);
    }
    export async function chmod(...args) {
        record("chmod", args);
    }
    export async function ensureDurableDirectory(...args) {
        record("ensureDurableDirectory", args);
    }
    export async function syncDirectory(...args) {
        record("syncDirectory", args);
    }
    export async function removeTemporary(path) {
        record("removeTemporary", [path]);
        await hooks.unlink(path);
    }
""")

OBJECT_LINK_DRIVER = js("""
    import assert from "node:assert/strict";
    import { AttachmentError, calls, hooks } from "./deps.mjs";
    import { publishStagedObject } from "./subject.mjs";

    const staged = { path: "/ROOT/tmp/staged-0001", boundary: "/ROOT", sha256: "digest-ok" };
    const target = "/ROOT/objects/digest-ok";

    function reset() {
        calls.length = 0;
        hooks.link = async () => {};
        hooks.rename = async () => {};
        hooks.unlink = async () => {};
        hooks.digest = async () => staged.sha256;
    }
    function codeError(code) {
        const error = new Error(code + ": mocked link error");
        error.code = code;
        return error;
    }
    function names() {
        return calls.map((call) => call[0]);
    }
    function renameCalls() {
        return calls.filter((call) => call[0] === "rename");
    }

    // 1. EACCES is the Android sepolicy signature: publish with an atomic
    //    same-directory rename and do NOT unlink the staging name (it moved).
    reset();
    hooks.link = async () => {
        throw codeError("EACCES");
    };
    await publishStagedObject("/ROOT", target, staged);
    assert.equal(renameCalls().length, 1, "EACCES must fall back to exactly one rename()");
    assert.equal(renameCalls()[0][1], staged.path, "rename() must move the staged path");
    assert.equal(renameCalls()[0][2], target, "rename() must publish at the target path");
    assert.ok(!names().includes("unlink"), "staged path must not be unlinked after rename moved it");

    // 2. EPERM must keep propagating (no rename fallback) - widening the gate to
    //    EPERM would hide real SELinux/ACL faults.
    reset();
    hooks.link = async () => {
        throw codeError("EPERM");
    };
    await assert.rejects(() => publishStagedObject("/ROOT", target, staged),
        (error) => error instanceof AttachmentError && error.cause?.code === "EPERM",
        "EPERM must be rethrown, not treated as the link fallback");
    assert.equal(renameCalls().length, 0, "EPERM must not trigger rename()");

    // 3. EXDEV must also propagate (cross-device is not the Android link ban).
    reset();
    hooks.link = async () => {
        throw codeError("EXDEV");
    };
    await assert.rejects(() => publishStagedObject("/ROOT", target, staged),
        (error) => error instanceof AttachmentError && error.cause?.code === "EXDEV");
    assert.equal(renameCalls().length, 0, "EXDEV must not trigger rename()");

    // 4. EEXIST with a matching digest: an existing identical object is fine;
    //    the staging name is unlinked and no rename happens.
    reset();
    hooks.link = async () => {
        throw codeError("EEXIST");
    };
    const published = await publishStagedObject("/ROOT", target, staged);
    assert.equal(published.sha256, staged.sha256);
    assert.ok(names().includes("digest"), "EEXIST must still run the digest verification");
    assert.ok(names().includes("unlink"), "EEXIST match must unlink the staging name");
    assert.equal(renameCalls().length, 0, "EEXIST must not trigger rename()");

    // 5. EEXIST with a mismatched digest is corruption and must still fail.
    reset();
    hooks.link = async () => {
        throw codeError("EEXIST");
    };
    hooks.digest = async () => "digest-other";
    await assert.rejects(() => publishStagedObject("/ROOT", target, staged),
        (error) => error instanceof AttachmentError && error.code === "ATTACHMENT_CORRUPT",
        "EEXIST digest mismatch must raise ATTACHMENT_CORRUPT");
    assert.equal(renameCalls().length, 0, "corrupt existing object must not be replaced by rename()");

    console.log("attachment object-link behaviour ok");
""")


def sim_attachment_object_link(block, root):
    d = make_sim_dir(root, "attachment-object-link")
    p = write_file(d, "subject.mjs", OBJECT_LINK_SOURCE)
    s = apply_block(block, p, "attachment object link")
    expect_in(s, "android-link-fallback", "object-link marker")
    expect_in(s, "await rename(staged.path, target);", "rename() fallback")
    expect_in(s, "stagedMoved = true;", "staged-moved tracking")
    expect_in(s, "if (!stagedMoved) await unlink(staged.path);", "unlink guarded by stagedMoved")
    expect_in(s, '} else if (code === "EACCES") {', "EACCES-only fallback gate")
    expect_in(s, "ATTACHMENT_CORRUPT", "EEXIST digest verification preserved")
    # Reverse assertion: object publication must NOT be widened to EPERM/EXDEV.
    expect_not_in(s, "EPERM", "EPERM in the object-publication gate")
    expect_not_in(s, "EXDEV", "EXDEV in the object-publication gate")
    check_node_syntax(p)


def sim_attachment_object_link_behaviour(block, root):
    d = make_sim_dir(root, "attachment-object-link-behaviour")
    write_file(d, "deps.mjs", OBJECT_LINK_DEPS)
    p = write_file(d, "subject.mjs", OBJECT_LINK_SOURCE)
    apply_block(block, p, "attachment object link (behaviour subject)")
    driver = write_file(d, "driver.mjs", OBJECT_LINK_DRIVER)
    r = run_node(driver, d)
    expect(r.returncode == 0, f"object-link behaviour failed: {(r.stderr or r.stdout).strip()}")


# ---------------------------------------------------------------------------
# 7. attachment-local -- alias publication symlink/copy fallback
# ---------------------------------------------------------------------------
ALIAS_SOURCE = js("""
    import { dirname, join, parse, resolve } from "node:path";
    import { constants } from "node:fs";
    import { chmod, link, mkdir, open, readFile, rename, rm, unlink, writeFile } from "node:fs/promises";

    import { AttachmentError } from "./deps.mjs";

    async function ensureDurableDirectory(path, boundary) {
        return path;
    }

    async function digestFile(path) {
        return path;
    }

    async function publishImmutableAlias(root, source, target, sha256) {
        const parent = dirname(target);
        try {
            await ensureDurableDirectory(parent, await resolve(root));
            try {
                await link(source, target);
            } catch (error) {
                /* v8 ignore next -- Private same-filesystem directories make EEXIST the only recoverable link race. */
                if (!(error instanceof Error && "code" in error && error.code === "EEXIST")) throw error;
                if (await digestFile(target) !== sha256) throw new AttachmentError("Stored attachment failed integrity verification.", "ATTACHMENT_CORRUPT");
            }
            await chmod(target, 256);
            return parent;
        } catch (error) {
            if (error instanceof AttachmentError) throw error;
            throw new AttachmentError("Unable to persist attachment.", "ATTACHMENT_WRITE_FAILED", { cause: error });
        }
    }

    async function stageImmutableObject(root, data, signal) {
        return { root, data, signal };
    }

    export { publishImmutableAlias, stageImmutableObject };
""")


def sim_attachment_alias_link(block, root):
    d = make_sim_dir(root, "attachment-alias-link")
    p = write_file(d, "subject.mjs", ALIAS_SOURCE)
    s = apply_block(block, p, "attachment alias link")
    expect_in(s, "android-alias-symlink", "alias marker")
    expect_in(s, 'import { dirname, join, parse, relative, resolve } from "node:path";',
              "relative added to the node:path import")
    expect_in(s, 'import { chmod, copyFile, link, mkdir, open, readFile, rename, rm, symlink, unlink, writeFile } from "node:fs/promises";',
              "copyFile/symlink added to the fs/promises import")
    expect_in(s, "await publishImmutableAliasFallback(source, target, sha256);", "alias fallback call")
    expect_in(s, "async function publishImmutableAliasFallback(source, target, sha256) {",
              "alias fallback helper definition")
    expect_in(s, "await symlink(relative(dirname(target), source), target);",
              "relative symlink first attempt")
    expect_in(s, "constants.COPYFILE_EXCL", "COPYFILE_EXCL no-clobber copy fallback")
    expect_in(s, "ENOTSUP", "ENOTSUP tolerated for symlink")
    expect_in(s, "EOPNOTSUPP", "EOPNOTSUPP tolerated for symlink")
    expect_re(s, r'code === "EACCES" \|\| code === "EPERM" \|\| code === "ENOSYS"',
              "alias fallback gate (EACCES/EPERM/ENOSYS)")
    expect(s.count("async function stageImmutableObject") == 1,
           "stageImmutableObject must not be duplicated by the helper insertion")
    check_node_syntax(p)


# ---------------------------------------------------------------------------
# 8. fs-local -- createIfAbsent keeps no-clobber, rename only when absent
# ---------------------------------------------------------------------------
FS_LOCAL_SOURCE = js("""
    import { lstat } from "node:fs/promises";
    import { isENOENT, isENOTDIR, link, rename, throwGuardedCreateFailure } from "./deps.mjs";

    export async function writeFileAtomic(absolutePath, content, mode, signal, internals = {}, options = {}) {
        const displayPath = options.displayPath ?? absolutePath;
        const tempPath = internals.tempPath;
        const linkFile = internals.linkFile ?? link;
        const inspectPublicationTarget = internals.inspectPublicationTarget ?? ((path) => lstat(path, { bigint: true }));
        const platform = internals.platform ?? process.platform;
        try {
            if (options.createIfAbsent) try {
                await linkFile(tempPath, absolutePath);
            } catch (error) {
                await throwGuardedCreateFailure(error, absolutePath, displayPath, inspectPublicationTarget);
            }
            else if (platform === "win32" && internals.existingDestination) try {
                await internals.replaceFile(absolutePath, tempPath);
            } catch (error) {
                if (!isENOENT(error)) throw error;
                await rename(tempPath, absolutePath);
            }
            else await rename(tempPath, absolutePath);
        } catch (error) {
            throw error;
        }
    }
""")

FS_LOCAL_DEPS = js("""
    export const hooks = {};
    export const calls = [];

    function record(name, args) {
        calls.push([name, ...args]);
    }
    function codeError(code) {
        const error = new Error(code + ": mocked fs error");
        error.code = code;
        return error;
    }

    export function isENOENT(error) {
        return error?.code === "ENOENT";
    }
    export function isENOTDIR(error) {
        return error?.code === "ENOTDIR";
    }
    export class GuardedCreateSentinel extends Error {}
    export async function link(...args) {
        record("link", args);
        return hooks.link(...args);
    }
    export async function rename(...args) {
        record("rename", args);
        return hooks.rename(...args);
    }
    export async function throwGuardedCreateFailure(...args) {
        record("throwGuardedCreateFailure", args);
        throw new GuardedCreateSentinel("guarded create failure (no overwrite)");
    }
""")

FS_LOCAL_DRIVER = js("""
    import assert from "node:assert/strict";
    import { calls, GuardedCreateSentinel, hooks } from "./deps.mjs";
    import { writeFileAtomic } from "./subject.mjs";

    function reset() {
        calls.length = 0;
        hooks.link = async () => {};
        hooks.rename = async () => {};
    }
    function codeError(code) {
        const error = new Error(code + ": mocked fs error");
        error.code = code;
        return error;
    }
    function count(name) {
        return calls.filter((call) => call[0] === name).length;
    }

    const absolutePath = "/home/dsh/work/notes.txt";
    const internals = { tempPath: "/home/dsh/work/.notes.txt.tmp" };
    const options = { createIfAbsent: true };
    const run = () => writeFileAtomic(absolutePath, "content", undefined, undefined, internals, options);

    // 0. Non-EACCES link failures keep the upstream guarded-create path.
    reset();
    internals.linkFile = async () => {
        throw codeError("EEXIST");
    };
    internals.inspectPublicationTarget = async () => ({ isFile: () => true });
    await assert.rejects(run, (error) => error instanceof GuardedCreateSentinel,
        "non-EACCES link failure must still call throwGuardedCreateFailure");
    assert.equal(count("rename"), 0, "non-EACCES failure must not rename");

    // 1. EACCES + target absent: publish with rename (no half-written file).
    reset();
    internals.linkFile = async () => {
        throw codeError("EACCES");
    };
    internals.inspectPublicationTarget = async () => {
        throw codeError("ENOENT");
    };
    await run();
    assert.equal(count("rename"), 1, "EACCES with absent target must rename the staged file");
    assert.equal(count("throwGuardedCreateFailure"), 0, "absent target must not raise a guarded create failure");
    assert.equal(calls.find((call) => call[0] === "rename")[1], internals.tempPath);
    assert.equal(calls.find((call) => call[0] === "rename")[2], absolutePath);

    // 2. EACCES + target exists: never overwrite; hand back to the guarded failure.
    reset();
    internals.linkFile = async () => {
        throw codeError("EACCES");
    };
    internals.inspectPublicationTarget = async () => ({ isFile: () => true });
    await assert.rejects(run, (error) => error instanceof GuardedCreateSentinel,
        "EACCES with an existing target must call throwGuardedCreateFailure");
    assert.equal(count("rename"), 0, "existing target must not be overwritten by rename");
    assert.equal(count("throwGuardedCreateFailure"), 1);

    // 3. EACCES + metadata probe fails with a non-ENOENT errno: do not guess.
    reset();
    internals.linkFile = async () => {
        throw codeError("EACCES");
    };
    internals.inspectPublicationTarget = async () => {
        throw codeError("EACCES");
    };
    await assert.rejects(run, (error) => error.code === "EACCES",
        "non-ENOENT metadata failures must propagate");
    assert.equal(count("rename"), 0, "unreadable target must not be renamed over");
    assert.equal(count("throwGuardedCreateFailure"), 0);

    // 4. EPERM is not the Android link ban: guarded failure, never rename.
    reset();
    internals.linkFile = async () => {
        throw codeError("EPERM");
    };
    internals.inspectPublicationTarget = async () => ({ isFile: () => true });
    await assert.rejects(run, (error) => error instanceof GuardedCreateSentinel);
    assert.equal(count("rename"), 0, "EPERM must not be widened into the rename fallback");

    console.log("fs-local createIfAbsent behaviour ok");
""")


def sim_fs_local_create(block, root):
    d = make_sim_dir(root, "fs-local-create")
    p = write_file(d, "subject.mjs", FS_LOCAL_SOURCE)
    s = apply_block(block, p, "fs-local create")
    expect_in(s, "android-fs-local-fallback", "fs-local marker")
    expect_in(s, 'if (error?.code !== "EACCES") {', "non-EACCES keeps upstream guarded path")
    expect_in(s, "await inspectPublicationTarget(absolutePath);", "target existence probe")
    expect_in(s, "if (!isENOENT(metadataError) && !isENOTDIR(metadataError)) throw metadataError;",
              "metadata probe error filtering")
    expect_in(s, "if (existing !== void 0) await throwGuardedCreateFailure(",
              "existing target refuses to overwrite")
    expect_in(s, "else await rename(tempPath, absolutePath);", "rename only when target is absent")
    expect_not_in(s, "EPERM", "EPERM in the fs-local create gate")
    check_node_syntax(p)


def sim_fs_local_create_behaviour(block, root):
    d = make_sim_dir(root, "fs-local-create-behaviour")
    write_file(d, "deps.mjs", FS_LOCAL_DEPS)
    p = write_file(d, "subject.mjs", FS_LOCAL_SOURCE)
    apply_block(block, p, "fs-local create (behaviour subject)")
    driver = write_file(d, "driver.mjs", FS_LOCAL_DRIVER)
    r = run_node(driver, d)
    expect(r.returncode == 0, f"fs-local behaviour failed: {(r.stderr or r.stdout).strip()}")


# ---------------------------------------------------------------------------
# 9. session-persistence-jsonl -- current pointer link() -> lstat+rename
# ---------------------------------------------------------------------------
SESSION_CURRENT_SOURCE = js("""
    import { link, lstat, mkdir, mkdtemp, open, readFile, readdir, realpath, rm, stat, truncate } from "node:fs/promises";
    import { dirname } from "node:path";

    const defaultFileSystem = {
        open: (path, flags, mode) => open(path, flags, mode),
        readFile: (path, signal) => readFile(path, signal === void 0 ? void 0 : { signal }),
        readdir: (path) => readdir(path),
        stat: (path) => stat(path, { bigint: true }),
        lstat: (path) => lstat(path),
        link,
        rm: (path) => rm(path, { force: true })
    };

    function isEEXIST(error) {
        return error?.code === "EEXIST";
    }

    async function syncDirectory(path, internals) {
        /* v8 ignore next -- Windows namespace operations request write-through directly. */
        if (internals.platform === "win32") return;
        const handle = await internals.fs.open(path, "r");
        try {
            await handle.sync();
        } finally {
            await handle.close();
        }
    }

    async function publishCurrentExclusive(staged, currentPath, internals) {
        if (internals.platform === "win32") try {
            await internals.publishNewWin32(staged, currentPath);
            return true;
        } catch (error) {
            /* v8 ignore else -- native helper tests own non-collision Win32 failures. */
            if (isEEXIST(error)) return false;
            /* v8 ignore next -- the filesystem error is already complete. */
            throw error;
        }
        try {
            await internals.fs.link(staged, currentPath);
        } catch (error) {
            /* v8 ignore else -- a non-collision filesystem error propagates unchanged. */
            if (isEEXIST(error)) return false;
            /* v8 ignore next -- the filesystem error is already complete. */
            throw error;
        }
        await syncDirectory(dirname(currentPath), internals);
        return true;
    }

    export { defaultFileSystem, isEEXIST, publishCurrentExclusive };
""")

SESSION_CURRENT_DRIVER = js("""
    import assert from "node:assert/strict";
    import { mkdtemp, writeFile } from "node:fs/promises";
    import { tmpdir } from "node:os";
    import { join } from "node:path";
    import { defaultFileSystem, publishCurrentExclusive } from "./subject.mjs";

    function codeError(code) {
        const error = new Error(code + ": mocked fs error");
        error.code = code;
        return error;
    }
    function makeFs(overrides) {
        const calls = [];
        const fs = {
            calls,
            link: async (...args) => {
                calls.push(["link", ...args]);
            },
            lstat: async (...args) => {
                calls.push(["lstat", ...args]);
                return { isFile: () => true };
            },
            rename: async (...args) => {
                calls.push(["rename", ...args]);
            },
            open: async (...args) => {
                calls.push(["open", ...args]);
                return {
                    sync: async () => {},
                    close: async () => {}
                };
            },
            ...overrides
        };
        return fs;
    }
    function count(fs, name) {
        return fs.calls.filter((call) => call[0] === name).length;
    }

    const staged = "/home/dsh/.dsh/sessions/current.jsonl.zstd.tmp";
    const currentPath = "/home/dsh/.dsh/sessions/current.jsonl";

    // 1. EACCES + lstat succeeds: the current pointer already exists, so report
    //    the collision instead of clobbering it.
    {
        const fs = makeFs({
            link: async () => {
                throw codeError("EACCES");
            }
        });
        const result = await publishCurrentExclusive(staged, currentPath, { platform: "linux", fs });
        assert.equal(result, false, "existing current pointer must report a collision");
        assert.equal(count(fs, "lstat"), 1, "existing check must use lstat");
        assert.equal(count(fs, "rename"), 0, "existing current pointer must not be renamed over");
    }

    // 2. EACCES + lstat ENOENT: no current pointer yet, so publish with rename.
    {
        const fs = makeFs({
            link: async () => {
                throw codeError("EACCES");
            },
            lstat: async () => {
                throw codeError("ENOENT");
            }
        });
        const result = await publishCurrentExclusive(staged, currentPath, { platform: "linux", fs });
        assert.equal(result, true, "absent current pointer must be published");
        const renames = fs.calls.filter((call) => call[0] === "rename");
        assert.equal(renames.length, 1, "absent current pointer must use rename exactly once");
        assert.equal(renames[0][1], staged);
        assert.equal(renames[0][2], currentPath);
    }

    // 3. EPERM must propagate untouched (no lstat/rename fallback).
    {
        const fs = makeFs({
            link: async () => {
                throw codeError("EPERM");
            }
        });
        await assert.rejects(() => publishCurrentExclusive(staged, currentPath, { platform: "linux", fs }),
            (error) => error.code === "EPERM");
        assert.equal(count(fs, "lstat"), 0, "EPERM must not trigger the existence probe");
        assert.equal(count(fs, "rename"), 0, "EPERM must not trigger rename");
    }

    // 4. EEXIST keeps the upstream collision result.
    {
        const fs = makeFs({
            link: async () => {
                throw codeError("EEXIST");
            }
        });
        assert.equal(await publishCurrentExclusive(staged, currentPath, { platform: "linux", fs }), false);
    }

    // 5. defaultFileSystem.rename exists AND the top-level rename import was
    //    completed (the patched default delegates to it).
    {
        assert.equal(typeof defaultFileSystem.rename, "function", "defaultFileSystem.rename is missing");
        const dir = await mkdtemp(join(tmpdir(), "dsh-session-current-"));
        const from = join(dir, "from");
        const to = join(dir, "to");
        await writeFile(from, "pointer");
        await defaultFileSystem.rename(from, to);
        const info = await defaultFileSystem.stat(to);
        assert.equal(info.isFile(), true, "defaultFileSystem.rename did not move the file (missing rename import)");
    }

    console.log("session current-pointer behaviour ok");
""")


def sim_session_current_link(block, root):
    d = make_sim_dir(root, "session-current-link")
    p = write_file(d, "subject.mjs", SESSION_CURRENT_SOURCE)
    s = apply_block(block, p, "session current link")
    expect_in(s, "android-session-current-fallback", "session current marker")
    expect_re(s, r'import \{[^}]*\brename\b[^}]*\} from "node:fs/promises";',
              "rename added to the fs/promises import")
    expect_in(s, "rename: (from, to) => rename(from, to),", "defaultFileSystem rename delegate")
    expect_in(s, 'if (error?.code === "EACCES") {', "EACCES-only fallback gate")
    expect_in(s, "await internals.fs.lstat(currentPath);", "existing-pointer probe")
    expect_in(s, "if (exists) return false;", "existing pointer reports collision")
    expect_in(s, "await internals.fs.rename(staged, currentPath);", "rename when pointer is absent")
    expect_not_in(s, "EPERM", "EPERM in the session current-pointer gate")
    check_node_syntax(p)


def sim_session_current_link_behaviour(block, root):
    d = make_sim_dir(root, "session-current-link-behaviour")
    p = write_file(d, "subject.mjs", SESSION_CURRENT_SOURCE)
    apply_block(block, p, "session current link (behaviour subject)")
    driver = write_file(d, "driver.mjs", SESSION_CURRENT_DRIVER)
    r = run_node(driver, d)
    expect(r.returncode == 0, f"session current-pointer behaviour failed: {(r.stderr or r.stdout).strip()}")


# ---------------------------------------------------------------------------
# 10. dsh-util-ripgrep -- PATH fallback when @vscode/ripgrep has no build
# ---------------------------------------------------------------------------
RG_SOURCE = js(r"""
    import { existsSync } from "node:fs";
    import { join, parse } from "node:path";
    //#region lib/types/index.js
    /** Packaged ripgrep resolution and subprocess execution, independent of tool or Remote consumers. */
    let rgPathPromise;
    /**
    * Resolve the packaged executable lazily, once per process. Single-file runtimes use an existing
    * `-rg` sidecar; Electron uses the unpacked ASAR path. Resolution failures reject
    * this call, not package loading. No system executable or remote fallback is used.
    * @returns the packaged executable's absolute path.
    */
    function resolveRgPath() {
        rgPathPromise ??= Promise.resolve().then(async () => {
            const executable = parse(process.execPath);
            const executableSidecar = process.platform === "win32" ? join(executable.dir, `${executable.name}-rg.exe`) : `${process.execPath}-rg`;
            if ("pkg" in process && existsSync(executableSidecar)) return executableSidecar;
            const dependency = (await import("@vscode/ripgrep")).rgPath;
            return process.versions.electron === void 0 ? dependency : dependency.replace(/\.asar(?=[\\/])/u, ".asar.unpacked");
        });
        return rgPathPromise;
    }
    /**
    * Start packaged ripgrep with explicit subprocess settings. `spec.argv` contains
    * only rg arguments, without an executable. This function prepends the resolved
    * rg executable path and `--no-config`, so ambient configuration cannot enable a
    * preprocessor. The caller owns exit classification and process cleanup.
    * @param subprocess - the composed subprocess service.
    * @param spec - cwd, rg arguments (without the executable), stdio, signal and termination grace.
    * @returns the live subprocess handle; resolution and synchronous spawn failures reject.
    */
    async function spawnRipgrep(subprocess, spec) {
        const executable = await resolveRgPath();
        return subprocess.spawn({
            ...spec,
            argv: [
                executable,
                "--no-config",
                ...spec.argv
            ]
        });
    }
    export { resolveRgPath, spawnRipgrep };
""")

RG_DRIVER = js("""
    import assert from "node:assert/strict";
    import { resolveRgPath } from "./subject.mjs";

    const mode = process.argv[2];
    const outcome = await resolveRgPath().then(
        (value) => ({ value }),
        (error) => ({ error })
    );

    if (mode === "path") {
        const expected = process.argv[3];
        assert.ok(outcome.value, `expected PATH fallback to resolve, got ${outcome.error}`);
        assert.equal(outcome.value, expected, "rgOnPath must return the executable found on PATH");
    } else if (mode === "missing") {
        assert.ok(outcome.error, "expected a rejection when neither @vscode/ripgrep nor PATH rg exists");
        assert.ok(
            outcome.error.code === "ERR_MODULE_NOT_FOUND" || String(outcome.error.message).includes("@vscode/ripgrep"),
            `expected the original packaged-resolution failure, got: ${outcome.error}`
        );
    } else {
        throw new Error(`unknown mode: ${mode}`);
    }
    console.log(`ripgrep behaviour ok (${mode})`);
""")


def sim_rg_path_fallback(block, root):
    d = make_sim_dir(root, "rg-path-fallback")
    p = write_file(d, "subject.mjs", RG_SOURCE)
    s = apply_block(block, p, "ripgrep PATH fallback")
    expect_in(s, "android-rg-path-fallback", "ripgrep marker")
    expect_in(s, 'import { accessSync, constants, existsSync } from "node:fs";',
              "accessSync/constants added to the node:fs import")
    expect_in(s, "A platform without a packaged build falls back to `rg` on PATH.",
              "resolveRgPath JSDoc updated")
    expect_not_in(s, "No system executable or remote fallback is used.", "stale JSDoc claim")
    expect_in(s, "let packagedFailure;", "packaged resolution failure captured")
    expect_in(s, "throw packagedFailure;", "original packaged failure rethrown when PATH has no rg")
    expect_in(s, "function rgOnPath() {", "rgOnPath helper")
    expect_in(s, "accessSync(candidate, constants.X_OK);", "X_OK executable probe")
    helper_at = s.index("function rgOnPath() {")
    anchor_at = s.index("* Start packaged ripgrep with explicit subprocess settings.")
    expect(helper_at < anchor_at, "rgOnPath must be inserted before spawnRipgrep's JSDoc anchor")
    check_node_syntax(p)


def sim_rg_path_fallback_behaviour(block, root):
    d = make_sim_dir(root, "rg-path-fallback-behaviour")
    p = write_file(d, "subject.mjs", RG_SOURCE)
    apply_block(block, p, "ripgrep PATH fallback (behaviour subject)")
    driver = write_file(d, "driver.mjs", RG_DRIVER)

    bindir = d / "bin"
    bindir.mkdir()
    fake_rg = bindir / "rg"
    fake_rg.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_rg.chmod(0o755)

    env_path = dict(os.environ)
    env_path["PATH"] = str(bindir)
    env_path.pop("NODE_PATH", None)
    r = run_node(driver, d, args=("path", str(fake_rg)), env=env_path)
    expect(r.returncode == 0, f"PATH fallback did not resolve the PATH rg: {(r.stderr or r.stdout).strip()}")

    emptydir = d / "empty"
    emptydir.mkdir()
    env_missing = dict(os.environ)
    env_missing["PATH"] = str(emptydir)
    env_missing.pop("NODE_PATH", None)
    r = run_node(driver, d, args=("missing",), env=env_missing)
    expect(r.returncode == 0, f"missing-rg rejection path failed: {(r.stderr or r.stdout).strip()}")


# ---------------------------------------------------------------------------
# run everything
# ---------------------------------------------------------------------------
with tempfile.TemporaryDirectory(prefix="dsh-patch-sim-") as _tmp:
    _root = pathlib.Path(_tmp)
    run_sim("common.gypi android_ndk_path", sim_common_gypi, BLOCKS["common.gypi"], _root)
    run_sim("session materialize link->rename", sim_session_materialize, BLOCKS["session materialize"], _root)
    run_sim("flock android fallback", sim_flock, BLOCKS["flock fallback"], _root)
    run_sim("rename-import completion", sim_rename_import, BLOCKS["rename-import"], _root)
    run_sim("attachment fsync EACCES gate", sim_attachment_fsync, BLOCKS["attachment fsync"], _root)
    run_sim("attachment fsync behaviour", sim_attachment_fsync_behaviour, BLOCKS["attachment fsync"], _root)
    run_sim("attachment object link gate", sim_attachment_object_link, BLOCKS["attachment object link"], _root)
    run_sim("attachment object link behaviour", sim_attachment_object_link_behaviour, BLOCKS["attachment object link"], _root)
    run_sim("attachment alias symlink fallback", sim_attachment_alias_link, BLOCKS["attachment alias link"], _root)
    run_sim("fs-local createIfAbsent gate", sim_fs_local_create, BLOCKS["fs-local create"], _root)
    run_sim("fs-local createIfAbsent behaviour", sim_fs_local_create_behaviour, BLOCKS["fs-local create"], _root)
    run_sim("session current-pointer gate", sim_session_current_link, BLOCKS["session current link"], _root)
    run_sim("session current-pointer behaviour", sim_session_current_link_behaviour, BLOCKS["session current link"], _root)
    run_sim("ripgrep PATH fallback gate", sim_rg_path_fallback, BLOCKS["ripgrep PATH fallback"], _root)
    run_sim("ripgrep PATH fallback behaviour", sim_rg_path_fallback_behaviour, BLOCKS["ripgrep PATH fallback"], _root)

if errors:
    print("patch simulation FAILED:")
    for error in errors:
        print("  -", error)
    sys.exit(1)

block_sims = len(passed) - sum(1 for name in passed if name.endswith("behaviour"))
behaviour_sims = sum(1 for name in passed if name.endswith("behaviour"))
print(
    f"OK: {len(blocks)} embedded python blocks, {len(passed)} patch simulations passed "
    f"({block_sims} block simulations + {behaviour_sims} node behaviour harnesses; "
    "correctness + idempotency + JS syntax + mocked EACCES/EPERM/EEXIST/EXDEV executions)"
)
