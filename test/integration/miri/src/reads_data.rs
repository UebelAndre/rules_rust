//! Reads a file named by the environment, which Miri allows only with
//! `-Zmiri-disable-isolation`.

fn main() {
    let path = std::env::var("DATA_FILE").expect("DATA_FILE is set by `env`");
    let content = std::fs::read_to_string(path).expect("the file is in `data`");
    assert_eq!(content.trim(), "read under Miri");
}
