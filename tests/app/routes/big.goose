namespace big;
import gooseberry;
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.header("X-Inject", "a\r\nSet-Cookie: b");
    for i in req.query_int("n", 0) { res.body.push('x'); }
}
