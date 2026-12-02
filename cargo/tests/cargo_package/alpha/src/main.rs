fn main() {
    let value: toml::Value = toml::from_str("answer = 42").expect("valid toml");
    println!("{} {}", alpha::beta_version(), value);
}
