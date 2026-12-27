// A chat room: open http://localhost:8080/chat?name=Ala in two windows.
namespace chat;

import gooseberry;

struct Say { text: const u8[:] }
struct Said { from: const u8[:], text: const u8[:] }

// A browser that asks for the page gets it; its WebSocket goes to open().
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.text(PAGE);
    res.content_type = "text/html; charset=utf-8";
}

fn open(req: gooseberry::Req&, ws: gooseberry::Ws&) {
    let name = req.query("name", "ktoś");
    if name.len > 40 { gooseberry::fail(400, "name is too long"); }
    ws.set_data(name);
    ws.subscribe("chat");
    gooseberry::publish_json("chat", Said { from: name, text: "(dołącza)" });
}

fn message(ws: gooseberry::Ws&, msg: const u8[:]) {
    var buf: u8[>..] = [];
    let say = gooseberry::parse_json<Say>(msg, buf);
    gooseberry::publish_json("chat", Said { from: ws.data(), text: say.text });
}

fn close(ws: gooseberry::Ws&) { gooseberry::publish_json("chat", Said { from: ws.data(), text: "(wychodzi)" }); }

const PAGE = """
    <!doctype html>
    <meta charset="utf-8">
    <title>gooseberry chat</title>
    <ul id="log"></ul>
    <form id="form"><input id="text" autofocus autocomplete="off"> <button>Wyślij</button></form>
    <script>
      const ws = new WebSocket(location.href.replace(/^http/, "ws"));
      const show = line => { log.appendChild(document.createElement("li")).textContent = line; };
      const log = document.getElementById("log"), text = document.getElementById("text");
      ws.onmessage = e => { const m = JSON.parse(e.data); show(m.error || m.from + ": " + m.text); };
      ws.onclose = () => show("(rozłączono)");
      document.getElementById("form").onsubmit = e => {
        e.preventDefault();
        ws.send(JSON.stringify({ text: text.value }));
        text.value = "";
      };
    </script>
    """;
