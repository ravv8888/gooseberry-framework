namespace user;
import gooseberry;
fn get(req: gooseberry::Req&, res: gooseberry::Res&) { res.text(str("user ", req.param("name"), " q=", req.query("q", "-"))); }
