// Turns the files under <app>/routes into <app>/routes.goose (and
// routes_workers.goose, the multi-threaded server):
//
//     goose gooseberry/routegen.goose -- path/to/app
//
//   routes/index.goose          /
//   routes/notes/index.goose    /notes
//   routes/notes/_id.goose      /notes/:id        _name is a parameter
//   routes/files/__path.goose   /files/*path      __name takes the rest of the path
//   routes/middleware.goose     fn before(req, res), run ahead of every route
//                               in its directory and below, outermost first
//
// Each file declares a namespace of its own and a function per method it
// answers: fn get, post, put, patch, delete. One with fn message(ws, text) is
// also a WebSocket, with fn open(req, ws) and fn close(ws) if it has them.
//
//   grpc/notes.proto            gRPC services and their messages. From it come
//   grpc/notes_pb.goose         the messages as structs (generated), and in
//   grpc/notes.goose            you write a function for each method
//   grpc/middleware.goose       fn before(call), run at the start of every call
import std;
import os;
import protogen;

const METHODS = ["get", "post", "put", "patch", "delete"];

struct Module {
    dir:     u8[..240],   // "" or "notes" or "notes/_id"
    file:    u8[..64],    // without .goose
    ns:      u8[..64],
    pattern: u8[..255],   // "/notes/:id"; empty for a middleware
    order:   u8[..255],   // sorts literals before parameters before the rest
    methods: bool[METHODS.len],
    message: bool,        // a WebSocket
    open:    bool,
    close:   bool,
}

fn is_ident(s: const u8[:]) -> bool {
    s.len > 0 && !ascii::is_digit(s[0]) && all(s) { ascii::is_alnum(it) || it == '_' }
}

fn die(msg: const u8[:]) { write_stderr(str("routegen: ", msg, "\n")); exit(1); }

// The name declared by a line like "namespace x;", or "".
fn declared_namespace(line: const u8[:]) -> const u8[:] {
    guard starts_with(line, "namespace ") else { return ""; }
    let name, _, ok = split_once(line[10..], ';');
    return if ok && !contains(name, '=') { trim(name) } else { "" };
}

fn declares_fn(line: const u8[:], name: const u8[:]) -> bool {
    guard starts_with(line, "fn ") else { return false; }
    let rest = trim_start(line[3..]);
    return starts_with(rest, name) && rest.len > name.len && rest[name.len] == '(';
}

fn read_module(root: const u8[:], dir: const u8[:], file: const u8[:]) -> Module {
    let rel = if dir.len > 0 { str(dir, "/", file, ".goose") } else { str(file, ".goose") };
    guard is_ident(file) && file.len <= 60 else {
        die(str("routes/", rel, ": a route's name may hold only letters, digits and '_', since Goose imports it by name"));
    }
    var m = Module { dir: dir, file: file, ns: "", pattern: "", order: "", methods: [false; METHODS.len], .. };
    var source: u8[>..] = [];
    guard read_file(str(root, "/routes/", rel), source) else { die(str("cannot read routes/", rel)); }
    var before = false;
    each_split(source, '\n') {
        if m.ns.len == 0 {
            let ns = declared_namespace(it);
            if ns.len > m.ns.cap { die(str("routes/", rel, ": namespace too long")); }
            m.ns.append(ns);
        }
        for name, i in METHODS { if declares_fn(it, name) { m.methods[i] = true; } }
        if declares_fn(it, "before") { before = true; }
        if declares_fn(it, "message") { m.message = true; }
        if declares_fn(it, "open") { m.open = true; }
        if declares_fn(it, "close") { m.close = true; }
    };
    if m.ns.len == 0 {
        die(str("routes/", rel, ": declare a namespace no other file uses, e.g. 'namespace ",
                if dir.len > 0 { "notes_" } else { "" }, file, ";'"));
    }
    if file == "middleware" {
        if !before { die(str("routes/", rel, ": a middleware declares 'fn before(req, res)'")); }
        return m;
    }
    if !m.message && !(any(m.methods) { it }) { die(str("routes/", rel, ": no 'fn get(', 'fn post(', 'fn message(', ... at the start of a line")); }

    var params: u8[..64][>..] = [];
    fn segment(s: const u8[:], last: bool) {
        if m.pattern.len + s.len + 2 > m.pattern.cap { die(str("routes/", rel, ": path too long")); }
        m.pattern.push('/');
        m.order.push('/');
        var name = s;
        if starts_with(s, "__") {
            if !last { die(str("routes/", rel, ": '", s, "' takes the rest of the path, so it must be a file, not a directory")); }
            name = s[2..];
            m.pattern.push('*');
            m.order.push('3');
        } else if s[0] == '_' {
            name = s[1..];
            m.pattern.push(':');
            m.order.push('2');
        } else { m.order.push('1'); }
        m.pattern.append(name);
        if s[0] != '_' { m.order.append(name); return; }
        if name.len == 0 { die(str("routes/", rel, ": a parameter needs a name")); }
        if (any(params) { it == name }) { die(str("routes/", rel, ": two parameters named '", name, "'")); }
        if params.len == 8 { die(str("routes/", rel, ": more than 8 parameters")); }
        params.push(name);
    }
    if dir.len > 0 { each_split(dir, '/') { segment(it, false); }; }
    if file != "index" { segment(file, true); }
    if m.pattern.len == 0 { m.pattern.push('/'); }
    return m;
}

fn scan(root: const u8[:]) -> Module[>..] {
    var modules: Module[>..] = [];
    if !is_dir(str(root, "/routes")) { return modules; }
    var dirs: u8[..240][>..] = [""];
    var at = 0;
    while at < dirs.len {
        let dir = dirs[at];
        at++;
        var names: u8[>..] = [];
        let path = if dir.len > 0 { str(root, "/routes/", dir) } else { str(root, "/routes") };
        guard list_dir(path, names) else { die(str("cannot list ", path)); }
        each_split(names, '\n') {
            if it.len > 0 && it[0] != '.' {
                if is_dir(str(path, "/", it)) {
                    guard is_ident(it) && it.len <= 60 && dir.len + it.len < 239 else {
                        die(str("routes/", dir, "/", it, ": a directory's name may hold only letters, digits and '_'"));
                    }
                    dirs.push(if dir.len > 0 { str(dir, "/", it) } else { str(it) });
                } else if ends_with(it, ".goose") {
                    modules.push(read_module(root, dir, it[..^6]));
                }
            }
        };
    }
    return modules;
}

fn check(modules: Module[:]) {
    fn name(m: Module&) -> u8[>..] {
        if m.dir.len > 0 { str("routes/", m.dir, "/", m.file, ".goose") } else { str("routes/", m.file, ".goose") }
    }
    for &a, i in modules {
        for &b in modules[..i] {
            if a.ns == b.ns { die(str(name(a), " and ", name(b), " both declare namespace ", a.ns)); }
            // Parameters differ only in name: neither could be told apart.
            if a.pattern.len > 0 && b.pattern.len > 0 && a.order == b.order {
                die(str(name(a), " and ", name(b), " answer the same paths"));
            }
        }
    }
}

// Whether the middleware in directory `outer` covers a route in `dir`.
fn covers(outer: const u8[:], dir: const u8[:]) -> bool {
    outer.len == 0 || outer == dir || (starts_with(dir, outer) && dir[outer.len] == '/')
}

// ---- gRPC --------------------------------------------------------------------------------

struct Handler { name: u8[..80], ns: u8[..64], source: u8[] }

// Reads grpc/<name>.goose, or gives an empty source.
fn read_handler(root: const u8[:], name: const u8[:]) -> Handler {
    var source: u8[>..] = [];
    if !read_file(str(root, "/grpc/", name, ".goose"), source) { return Handler { name: name, ns: "", source: "" }; }
    var ns: u8[>..] = [];
    each_split(source, '\n') { if ns.len == 0 { ns.append(declared_namespace(it)); } };
    if ns.len == 0 || ns.len > 64 { die(str("grpc/", name, ".goose: declare a namespace no other file uses, e.g. 'namespace ", name, ";'")); }
    return Handler { name: name, ns: ns, source: source };
}

fn has_fn(h: Handler&, name: const u8[:]) -> bool {
    var found = false;
    each_split(h.source, '\n') { if declares_fn(it, name) { found = true; } };
    return found;
}

// Writes grpc/*_pb.goose; what routes.goose needs goes to `imports` and `calls`.
fn generate_grpc(root: const u8[:], modules: Module[:], imports: u8[>..]&, calls: u8[>..]&) {
    if !is_dir(str(root, "/grpc")) { return; }
    var listing: u8[>..] = [];
    guard list_dir(str(root, "/grpc"), listing) else { die(str("cannot list ", root, "/grpc")); }
    var names: u8[..80][>..] = [];
    each_split(listing, '\n') {
        if ends_with(it, ".proto") {
            guard is_ident(it[..^6]) && it.len <= 60 else { die(str("grpc/", it, ": the name may hold only letters, digits and '_'")); }
            names.push(it[..^6]);
        }
    };
    sort(names) { a, b => compare(a, b) < 0 };
    var known: protogen::Known[>..] = [];
    protogen::add_google(known);
    fn parse(p: protogen::Proto&) {
        var source: u8[>..] = [];
        guard read_file(str(root, "/", p.path), source) else { die(str("cannot read ", p.path)); }
        protogen::parse(p, p.path, source);
    }
    // First only for the types, since the files may refer to each other.
    for name in names {
        var p = protogen::Proto { path: str("grpc/", name, ".proto"), ns: str(name, "_pb"), .. };
        parse(p);
        protogen::announce(p, known);
    }
    let before = read_handler(root, "middleware");
    if before.ns.len > 0 {
        if !has_fn(before, "before") { die("grpc/middleware.goose: a middleware declares 'fn before(call)'"); }
        imports.append("import grpc.middleware;\n");
    }
    var used: u8[..64][>..] = [];
    for &m in modules { used.push(m.ns); }
    if before.ns.len > 0 { used.push(before.ns); }
    for name in names {
        var p = protogen::Proto { path: str("grpc/", name, ".proto"), ns: str(name, "_pb"), .. };
        parse(p);
        protogen::link(p, known);
        var others: u8[>..] = [];
        for other in names { if other != name && protogen::uses(p, str(other, "_pb")) { format(others, "import grpc.", other, "_pb;\n"); } }
        var out: u8[>..] = [];
        protogen::write_goose(out, p, others, false);
        save(str(root, "/grpc/", p.ns, ".goose"), out);
        format(imports, "import grpc.", p.ns, ";\n");
        if p.methods.len == 0 { continue; }
        let h = read_handler(root, name);
        if h.ns.len == 0 { die(str("grpc/", name, ".goose is missing: it implements the services of grpc/", name, ".proto")); }
        for u in used { if u == h.ns { die(str("grpc/", name, ".goose: another file declares namespace ", h.ns, " too")); } }
        if h.ns == p.ns { die(str("grpc/", name, ".goose: namespace ", h.ns, " is that of the generated messages")); }
        used.push(h.ns);
        format(imports, "import grpc.", name, ";\n");
        for &m in p.methods { write_call(calls, p, m, h, before.ns); }
    }
}

fn write_call(out: u8[>..]&, p: protogen::Proto&, m: protogen::Method&, h: Handler&, before: const u8[:]) {
    let f = protogen::snake(m.name);
    fn need(name: const u8[:], signature: const u8[:]) {
        if !has_fn(h, name) { die(str("grpc/", h.name, ".goose: ", m.name, " needs 'fn ", name, signature, "' at the start of a line")); }
    }
    let answers = if m.streams_out { str("") } else { str(" -> ", m.out_type) };
    let taking = str("(call: gooseberry::Call&, m: ", m.in_type, "&)");
    need(f, str(taking, if m.streams_in { "" } else { answers[..] }));
    let at_end = str(f, "_end");
    if m.streams_in && !m.streams_out { need(at_end, str("(call: gooseberry::Call&)", answers)); }

    format(out, "    if call.req.path == \"/", m.service, "/", m.name, "\" {\n");
    if !m.streams_in { out.append("        if !gooseberry::whole(call) { return; }\n"); }
    if before.len > 0 { format(out, "        if call.first { ", before, "::before(call); }\n"); }
    let decode = str("let m = ", protogen::decoder(m.in_type), "(input);");
    if m.streams_in {
        format(out, "        if call.has && !call.done {\n            ", decode, "\n            ", h.ns, "::", f, "(call, m);\n        }\n");
        out.append("        if call.last && !call.done {\n");
        if !m.streams_out { format(out, "            let answer = ", h.ns, "::", at_end, "(call);\n            gooseberry::send(call, answer);\n"); }
        else if has_fn(h, at_end) { format(out, "            ", h.ns, "::", at_end, "(call);\n"); }
        out.append("            gooseberry::finish(call);\n        }\n");
    } else {
        format(out, "        ", decode, "\n");
        if m.streams_out { format(out, "        ", h.ns, "::", f, "(call, m);\n        if !call.open { gooseberry::finish(call); }\n"); }
        else { format(out, "        let answer = ", h.ns, "::", f, "(call, m);\n        gooseberry::send(call, answer);\n        gooseberry::finish(call);\n"); }
    }
    out.append("        return;\n    }\n");
    print("  /", m.service, "/", m.name, "  (gRPC)");
}

fn generate(out: u8[>..]&, modules: Module[:], imports: const u8[:], calls: const u8[:]) {
    out.append("""
        // Generated by gooseberry/routegen.goose from the files under routes/. Do not edit.
        namespace routes;

        import gooseberry;

        """);
    for &m in modules {
        out.append("import routes.");
        for c in m.dir { out.push(if c == '/' { '.' } else { c }); }
        if m.dir.len > 0 { out.push('.'); }
        format(out, m.file, ";\n");
    }
    out.append(imports);
    out.append("\nfn dispatch(req: gooseberry::Req&, res: gooseberry::Res&) {\n");
    for &m, number in modules {
        if m.pattern.len == 0 { continue; }
        format(out, "    if gooseberry::route(req, \"", m.pattern, "\") {\n");
        // modules is sorted with outer directories first.
        for &w in modules {
            if w.pattern.len == 0 && covers(w.dir, m.dir) { format(out, "        ", w.ns, "::before(req, res);\n"); }
        }
        if m.message {
            format(out, "        if gooseberry::upgrade(req, res, ", number, ") {\n");
            if m.open { format(out, "            var ws = gooseberry::socket(req, res);\n            ", m.ns, "::open(req, ws);\n"); }
            out.append("            return;\n        }\n");
        }
        var allow: u8[>..] = [];
        if m.message && !m.methods[0] {
            out.append("        if req.method == \"GET\" { gooseberry::upgrade_required(res); }\n");
            allow.append("GET, ");
        }
        for method, i in METHODS {
            if !m.methods[i] { continue; }
            var upper: u8[..8] = method;
            to_upper(upper);
            format(out, "        if req.method == \"", upper, "\"");
            if method == "get" { out.append(" || req.method == \"HEAD\""); }
            format(out, " { ", m.ns, "::", method, "(req, res); return; }\n");
            format(allow, upper, if method == "get" { ", HEAD, " } else { ", " });
        }
        format(out, "        gooseberry::no_method(req, res, \"", allow, "OPTIONS\");\n        return;\n    }\n");
    }
    out.append("""
            gooseberry::fail(404, "not found");
        }

        """);
    // A WebSocket's events go to the file that accepted it.
    out.push('\n');
    fn events(signature: const u8[:], call: const u8[:], wanted: bool[:]) {
        format(out, "fn ", signature, " {\n    match route {\n");
        for &m, number in modules { if wanted[number] { format(out, "        ", number, " => { ", m.ns, "::", call, "; },\n"); } }
        out.append("        _ => {},\n    }\n}\n\n");
    }
    var wanted: bool[>..] = [];
    for &m in modules { wanted.push(m.message); }
    events("message(route: i32, ws: gooseberry::Ws&, msg: const u8[:])", "message(ws, msg)", wanted);
    for &m, i in modules { wanted[i] = m.message && m.close; }
    events("close(route: i32, ws: gooseberry::Ws&)", "close(ws)", wanted);
    format(out, "fn rpc(call: gooseberry::Call&, input: const u8[:]) {\n", calls, "    gooseberry::no_rpc(call);\n}\n\n");
    out.append("""
        // One thread, in this process. Works under `goose run` too.
        fn serve(cfg: gooseberry::Config) {
            let listener = gooseberry::open(cfg);
            let l = gooseberry_net::loop_new(listener);
            gooseberry::drive(l, cfg, dispatch, message, close, rpc);
            gooseberry_net::loop_free(l);
        }

        """);
}

// A file of its own, since a program that contains a thread can't `goose run`.
const WORKERS = """
    // Generated by gooseberry/routegen.goose. Do not edit.
    namespace routes_workers;

    import gooseberry;
    import routes;

    // cfg.workers threads, any of which takes the next request, so that as many
    // handlers can run at once. Each has its OWN copy of every global. A handler
    // that aborts costs its client a 500 and restarts that worker. Needs `goose build`.
    fn serve(cfg: gooseberry::Config) {
        let listener = gooseberry::open(cfg);
        let count = if cfg.workers > 0 { cfg.workers } else { gooseberry_net::default_workers() };
        var ids: i64[>..] = [];
        for i in count { ids.push(thread_spawn(supervise, gooseberry_net::loop_new(listener), cfg)); }
        for id in ids { thread_wait(id); }
    }

    thread_fn supervise(l: u64, cfg: gooseberry::Config) {
        var why: u8[>..] = [];
        while !thread_wait(thread_spawn_contained(work, l, cfg), why) {
            print("gooseberry: a handler crashed: ", why);
            why.clear();
        }
        gooseberry_net::loop_free(l);
    }

    thread_fn work(l: u64, cfg: gooseberry::Config) { gooseberry::drive(l, cfg, routes::dispatch, routes::message, routes::close, routes::rpc); }

    """;

// Writes only what changed, so that builds and editors see no needless edits.
fn save(path: const u8[:], text: const u8[:]) {
    var old: u8[>..] = [];
    if read_file(path, old) && old == text { return; }
    guard write_file(path, text) else { die(str("cannot write ", path)); }
}

fn main() {
    let a = args();
    guard a.len == 2 else { die("usage: goose gooseberry/routegen.goose -- <app directory>"); }
    let root = if a[1].len > 1 && ends_with(a[1], "/") { a[1][..^1] } else { a[1] };
    var modules = scan(root);
    if !(any(modules) { it.pattern.len > 0 }) && !is_dir(str(root, "/grpc")) { die(str("no routes under ", root, "/routes")); }
    check(modules);
    sort(modules) { a, b =>
        let c = compare(a.order, b.order);
        if c != 0 { c < 0 } else { compare(a.dir, b.dir) < 0 }
    };
    var imports: u8[>..] = [];
    var calls:   u8[>..] = [];
    generate_grpc(root, modules, imports, calls);
    var out: u8[>..] = [];
    generate(out, modules, imports, calls);
    save(str(root, "/routes.goose"), out);
    save(str(root, "/routes_workers.goose"), WORKERS);
    for &m in modules { if m.pattern.len > 0 { print("  ", m.pattern, if m.message { "  (WebSocket)" } else { "" }); } }
}
