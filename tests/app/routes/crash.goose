namespace crash;
import gooseberry;
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    let xs = [1, 2, 3];
    res.text(str(xs[req.query_int("i", 0)]));
}
