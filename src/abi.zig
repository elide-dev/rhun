// Shared value types and C calling conventions for the independently linked
// builder, portable stages, native app, and host tests.
pub const STAMP = "Rhun-v1-keyslot-19e72d642e5b4eea";
// A descriptor covers all platforms and formats. One installation selects
// a single base and up to MAX_COMPONENTS overlays from those distributions.
pub const SLOT = 256 << 10;
pub const MAX_ASSETS = 128;
pub const MAX_COMPONENTS = 64;
pub const MAX_ARCHIVES = 1 + MAX_COMPONENTS;
pub const chunk_size = 4 << 20;
pub const MAX_SIG = 2048;
pub const MAX_IMAGE = 64 << 20;
pub const MAX_JOBS = 16;
pub const Byte = u8;
pub const Config = extern struct { stamp: [40]u8, length: u64, key: [560]u8 };
pub const Envelope = extern struct { run: [SLOT]u8, sig: [MAX_SIG]u8, n: usize, s: usize };
pub const Asset = extern struct {
    os: [16]u8,
    arch: [16]u8,
    cpu: [16]u8,
    flavor: [32]u8,
    format: [12]u8,
    size: u64,
    sha: [65]u8,
    url: [1024]u8,
    github: [1024]u8,
    publisher: [65]u8,
    member: [256]u8,
    entries: c_uint,
    expanded: u64,
    roots: [512]u8,
    component: [32]u8,
    requirement: [24]u8,
    blake3: bool,
    release_subject: bool,
    chunk_start: u16, // One-based index into Release.chunks.
};
pub const Question = c_uint;
pub const METHOD = 0;
pub const PATH_CHANGE = 1;
pub const CLEANUP = 2;
pub const CONFIRM = 3;
pub const REPORT = 4;
pub const QUESTION_COUNT = 5;
pub const Release = extern struct {
    attested: bool,
    interactive: bool,
    opt_out: bool,
    endpoint: [512]u8,
    project: [129]u8,
    proof: [*c]u8,
    source: [160]u8,
    commit: [41]u8,
    release_bundle: [*c]u8,
    release_repository: [160]u8,
    release_tag: [128]u8,
    release_commit: [41]u8,
    questions: [QUESTION_COUNT][128]u8,
    name: [32]u8,
    version: [48]u8,
    color: c_uint,
    count: c_uint,
    skin: [12]u8,
    rgb: [3]c_uint,
    palette: bool,
    directory: [64]u8,
    home_env: [64]u8,
    manifest: [64]u8,
    launcher: [64]u8,
    publishing_ref: [144]u8,
    rules: [MAX_COMPONENTS][512]u8,
    rule_count: usize,
    assets: [MAX_ASSETS]Asset,
    chunks: [2048][32]u8,
};
pub const Terminal = extern struct {
    colors: c_int,
    unicode: bool,
    emoji: bool,
    interactive: bool,
    width: c_int,
    height: c_int,
};
pub const Presentation = extern struct {
    release: [*c]const Release,
    asset: [*c]const Asset,
    skin: [*c]const u8,
    jobs: c_int,
    preview: bool,
    plain: bool,
    signed_stage: bool,
};
pub const Skin = extern struct {
    name: [*c]const u8,
    symbol: [*c]const u8,
    emoji: [*c]const u8,
    color: [3]c_uint,
};
pub const Frame = extern struct {
    app: Presentation,
    term: Terminal,
    skin: Skin,
    phase: Phase,
    done: usize,
    total: usize,
    elapsed: f64,
    phase_time: f64,
    retry: bool,
    complete: bool,
    local: bool,

    pub fn streaming(self: *const Frame) bool {
        if (self.phase != EXTRACT or self.app.preview or self.total == 0) return false;
        const asset: *const Asset = self.app.asset;
        const mem = @import("std").mem;
        const format = mem.sliceTo(&asset.format, 0);
        return mem.eql(u8, format, "tgz") or mem.eql(u8, format, "txz") or mem.eql(u8, format, "tzst");
    }
};
pub const Phase = c_uint;
pub const DOWNLOAD = 0;
pub const READ_ARCHIVE = 1;
pub const VERIFY = 2;
pub const EXTRACT = 3;
pub const INSTALL = 4;
pub const Integration = extern struct {
    add_path: bool,
    reg: bool,
    shell: [*c]const u8,
    summary: [4096]u8,
    bin: [2048]u8,
    profile: [1536]u8,
    launcher: [48]u8,
    home_len: usize,
    path_explicit: bool,
    command: [*c]const u8,
    target: [2176]u8,
};
pub const Plan = extern struct {
    app: Presentation,
    integration: Integration,
    prefix: [*c]const u8,
    archive: [*c]const u8,
    home: [*c]const u8,
    sandbox: [*c]const u8,
    interactive: bool,
    require_attestation: bool,
    report_success: bool,
    report_failure: bool,
    ask_failure: bool,
    previous: [1024]u8,
    device: u64,
    inode: u64,
    component_count: usize,
    components: [MAX_COMPONENTS][*c]const Asset,
    component_archives: [MAX_COMPONENTS][*c]const u8,
    preserve: bool,
    requested: [MAX_COMPONENTS]bool,
    keeping: [MAX_COMPONENTS]bool,
};
pub const Outcome = c_uint;
pub const SETUP_ERROR = 0;
pub const DOWNLOAD_ERROR = 1;
pub const VERIFY_ERROR = 2;
pub const EXTRACT_ERROR = 3;
pub const INSTALL_ERROR = 4;
pub const INTEGRATION_ERROR = 5;
pub const CRASH = 6;
pub const SUCCESS = 7;
pub const FILE = anyopaque;
pub extern fn die([*c]const u8) noreturn;
pub extern fn token([*c]const u8) bool;
pub extern fn valid_skin([*c]const u8) bool;
pub extern fn native_asset([*c]const Asset) bool;
pub extern fn parse([*c]u8, [*c]Release) bool;
pub extern fn public_key([*c]Config, [*c]const u8, usize) void;
pub extern fn check_signature([*c]const Config, [*c]const Envelope) void;
pub extern fn prepare([*c]const u8, [*c]const Config, [*c]Envelope, [*c]const u8, usize) void;
pub extern fn parse_checked([*c]u8, [*c]Release) void;
pub extern fn validate([*c]const u8, [*c]const Config, [*c]const Envelope, [*c]Release) void;
pub extern fn package([*c]const u8, [*c]const Config, [*c]const Envelope, [*c]usize) [*c]u8;
pub extern fn inspect([*c]const u8, usize, [*c]const Config, [*c]Release) void;
pub extern fn terminal_detect(c_int) Terminal;
pub extern fn choose_skin(Presentation) Skin;
pub extern fn paint([*c]const Frame, c_int) c_int;
pub extern fn accent(?*FILE, Terminal, c_uint) void;
pub extern fn ui_start(Presentation) bool;
pub extern fn ui_phase(Phase, usize) void;
pub extern fn ui_update(usize) void;
pub extern fn ui_retry() void;
pub extern fn ui_finish(bool) void;
pub extern fn ui_preview(usize) void;
pub extern fn tern_open([*c]const u8, [*c]const u8, [*c]const c_uint) bool;
pub extern fn tern_progress([*c]const u8, usize, usize) void;
pub extern fn tern_close(bool) void;
pub extern fn tern_help([*c]const u8, [*c]const u8, [*c]const c_uint) bool;
pub extern fn tern_option([*c]const u8, [*c]const u8) void;
pub extern fn tern_end_help() void;
pub extern fn help(Presentation) void;
pub extern fn distributions([*c]const Release) void;
pub extern fn describe([*c]const Plan, bool) void;
pub extern fn check_terminal([*c]const Plan) void;
pub extern fn prompt_supported([*c]const Plan) bool;
pub extern fn report_consent([*c]const Plan, [*c]const u8) bool;
pub extern fn questions([*c]Plan) bool;
pub extern fn record_install([*c]const Plan, [*c]const u8) bool;
pub extern fn archive_previous([*c]const Plan) bool;
pub extern fn report_policy([*c]Plan, bool, bool) void;
pub extern fn report_begin([*c]const Plan) void;
pub extern fn report_phase(Outcome) void;
pub extern fn failure_policy([*c]const Plan) [*c]const u8;
pub extern fn transport_configure([*c]const u8, bool) bool;
pub extern fn transport_policy() [*c]const u8;
pub extern fn transport_post([*c]const u8, [*c]const u8, [*c]const u8) bool;
pub extern fn integration_plan([*c]Integration, [*c]const u8, [*c]const u8) bool;
pub extern fn integration_apply([*c]const Integration) bool;
pub extern fn sandbox_plan(bool) [*c]const u8;
pub extern fn native_run([*c]Asset, [*c]u8, bool) c_int;
pub extern fn unpack([*c]u8, usize, [*c]const u8, [*c]const Asset, bool) bool;
pub extern fn sample_mbps([*c]const Asset) f64;
pub extern var jobs: c_int;
pub const Worker = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;
pub extern fn parallel(Worker, c_int) bool;
