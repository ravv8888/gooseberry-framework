// Takes its time, as a handler that waits for a database does.
namespace slow;

import gooseberry;
import os;

fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    if req.query("topic").len > 0 { gooseberry::publish(req.query("topic"), "begun"); }
    sleep_ms(req.query_int("ms", 0));
    res.text("slow");
}
