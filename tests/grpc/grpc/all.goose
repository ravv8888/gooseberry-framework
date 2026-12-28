namespace all_rpc;

import gooseberry;
import std;
import os;

fn echo(call: gooseberry::Call&, m: all_pb::Every&) -> all_pb::Every { return copy(m); }

fn fail(call: gooseberry::Call&, m: all_pb::Text&) -> all_pb::Text {
    if m.text == "crash" { let a = [1, 2]; print(a[m.n]); }
    if m.text == "http" { gooseberry::fail(m.n, "zażółć 100%\n"); }
    if m.text == "trailer" { gooseberry::set_trailer(call, "x-why", "because"); }
    gooseberry::fail_rpc(m.n, m.text);
}

fn get_http_meta(call: gooseberry::Call&, m: google_pb::Empty&) -> all_pb::Text {
    gooseberry::set_header(call, "X-Head", "one");
    gooseberry::set_trailer(call, "x-tail", "two");
    gooseberry::set_trailer(call, "x-tail", "three");
    return all_pb::Text { text: str(gooseberry::header(call, "X-Me")), .. };
}

fn big(call: gooseberry::Call&, m: all_pb::Text&) -> all_pb::Text {
    var s: u8[>..] = [];
    for i in m.n { s.push('a' + (i % 26) as! u8); }
    return all_pb::Text { text: s, n: m.text.len as! i32 };
}

fn time(call: gooseberry::Call&, m: google_pb::Timestamp&) -> google_pb::Timestamp {
    let t = gooseberry::from_timestamp(m);
    gooseberry::set_header(call, "x-time", t.text);
    return gooseberry::to_timestamp(t);
}

fn count(call: gooseberry::Call&, m: all_pb::Text&) {
    for i in m.n {
        if i == 5 && m.text == "fail" { gooseberry::fail(404, "enough"); }
        let t = all_pb::Text { text: str(m.text, i), n: i };
        gooseberry::send(call, t);
    }
}

fn watch(call: gooseberry::Call&, m: all_pb::Text&) {
    gooseberry::subscribe(call, m.text);
    let t = all_pb::Text { text: "ready", .. };
    gooseberry::send(call, t);
}

fn sum(call: gooseberry::Call&, m: all_pb::Text&) {
    if m.n < 0 { gooseberry::fail(400, "negative"); }
    let before, _ = parse_int(gooseberry::data(call));
    gooseberry::set_data(call, str(before + m.n));
}
fn sum_end(call: gooseberry::Call&) -> all_pb::Text {
    let total, _ = parse_int(gooseberry::data(call));
    return all_pb::Text { text: "sum", n: total as i32 };
}

fn chat(call: gooseberry::Call&, m: all_pb::Text&) {
    if m.text == "bye" { gooseberry::finish(call); }
    if m.text == "nap" { // the client may be gone when it wakes up
        gooseberry::set_data(call, "napped");
        sleep_ms(m.n);
        gooseberry::subscribe(call, "chat");
        gooseberry::set_data(call, str(gooseberry::data(call), "!"));
    }
    if m.text == "twice" { gooseberry::send(call, m); }
    gooseberry::send(call, m);
    if m.text == "after" { gooseberry::finish(call); }
}

fn room(call: gooseberry::Call&, m: all_pb::Text&) {
    if gooseberry::data(call).len == 0 {
        gooseberry::set_data(call, m.text);
        gooseberry::subscribe(call, "room");
        let t = all_pb::Text { text: "joined", .. };
        gooseberry::send(call, t);
        return;
    }
    let t = all_pb::Text { text: str(gooseberry::data(call), ": ", m.text), n: m.n };
    gooseberry::publish_message("room", t);
}
fn room_end(call: gooseberry::Call&) {
    let t = all_pb::Text { text: "left", .. };
    gooseberry::send(call, t);
}
