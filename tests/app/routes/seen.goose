// What the handler sees of the request.
namespace seen;
import gooseberry;
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.text(str(req.version, " host=", req.header("host"), " cookie=", req.header("cookie"), " n=", req.headers.len));
    res.header("Connection", "close"); // has no place in HTTP/2 and 3
}
