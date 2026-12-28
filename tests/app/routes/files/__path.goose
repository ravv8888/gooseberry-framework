namespace files;
import gooseberry;
fn get(req: gooseberry::Req&, res: gooseberry::Res&) { res.text(str("file ", req.param("path"))); }
