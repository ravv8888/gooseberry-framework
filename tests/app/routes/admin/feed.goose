namespace feed;
import gooseberry;
// Behind the middleware, and nothing but a WebSocket.
fn message(ws: gooseberry::Ws&, msg: const u8[:]) { ws.send(msg); }
