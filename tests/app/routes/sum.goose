// Reading a body that isn't a plain struct, with std's json::Reader.
namespace sum;
import gooseberry;
import json;

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    var total = 0;
    var r = json::reader(req.body);
    json::each_element(r) { total += json::read_int(r); };
    if !json::finish(r) { gooseberry::fail(400, json::message(r)); }
    res.text(str(total));
}
