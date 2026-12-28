namespace room;
import gooseberry;
import os;

struct Pair { a: i64, b: const u8[:] }

fn open(req: gooseberry::Req&, ws: gooseberry::Ws&) {
    ws.subscribe("half-open"); // must not outlive a refusal
    if req.query("refuse") != "" { gooseberry::fail(403, "refused"); }
    ws.unsubscribe("half-open");
    ws.set_data(req.param("room"));
    ws.subscribe("everyone");
    ws.subscribe(req.param("room"));
    ws.send(str("hello ", ws.data()));
    if req.query("brief") != "" { ws.disconnect(4000, "brief"); }
}

fn message(ws: gooseberry::Ws&, msg: const u8[:]) {
    if ws.binary { ws.send_binary(msg); return; }
    let command, arg, _ = split_once(msg, ' ');
    if command == "pub" { gooseberry::publish(ws.data(), arg); }
    else if command == "nap" { sleep_ms(400); ws.send("rested"); }
    else if command == "both" { gooseberry::publish(ws.data(), arg); ws.send("mine"); }
    else if command == "leave" { ws.unsubscribe(ws.data()); ws.send("left"); }
    else if command == "json" {
        var buf: u8[>..] = [];
        let p = gooseberry::parse_json<Pair>(arg, buf);
        ws.json(Pair { a: p.a + 1, b: p.b });
    } else if command == "end" { ws.send("last"); ws.disconnect(4001, "asked"); ws.send("never"); }
    else if command == "crash" { abort("on request"); }
    else { ws.send(msg); }
}

fn close(ws: gooseberry::Ws&) { gooseberry::publish(ws.data(), str("gone from ", ws.data())); }
