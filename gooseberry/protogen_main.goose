// Makes Goose of one .proto file: goose gooseberry/protogen_main.goose -- in.proto out_pb.goose
import std;
import os;
import protogen;

fn main() {
    let a = args();
    if a.len != 3 || !ends_with(a[2], "_pb.goose") { protogen::die("usage: goose gooseberry/protogen_main.goose -- in.proto out_pb.goose"); }
    var source: u8[>..] = [];
    if !read_file(a[1], source) { protogen::die(str("cannot read ", a[1])); }
    let slash = rfind(a[2], "/");
    var p = protogen::Proto { path: a[1], ns: a[2][slash + 1..^6], .. };
    protogen::parse(p, a[1], source);
    var known: protogen::Known[>..] = [];
    if p.package != "google.protobuf" { protogen::add_google(known); }
    protogen::announce(p, known);
    protogen::link(p, known);
    var out: u8[>..] = [];
    protogen::write_goose(out, p, "", p.package == "google.protobuf");
    if !write_file(a[2], out) { protogen::die(str("cannot write ", a[2])); }
}
