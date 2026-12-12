//! Undefined behavior which a native run does not notice.

/// Reads through a pointer to a local which is gone.
pub fn read_dangling() -> u32 {
    let pointer = {
        let value = 7_u32;
        &raw const value
    };
    // The read is of a dead stack slot: undefined, and in practice still 7.
    unsafe { pointer.read_volatile() }
}

#[cfg(test)]
mod tests {
    #[test]
    fn reads() {
        let _ = super::read_dangling();
    }
}
