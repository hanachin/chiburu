fn main() {
    let a = std::env::args().collect::<Vec<_>>();
    let bytes = wat::parse_file(&a[1]).expect("valid test-only WAT");
    std::fs::write(&a[2], bytes).unwrap();
}
