//! A bump arena handing out indices, the storage of `list`.

/// Values addressed by the index they were stored at.
pub struct Arena<T> {
    values: Vec<T>,
}

impl<T> Arena<T> {
    /// An empty arena.
    pub fn new() -> Self {
        Self { values: Vec::new() }
    }

    /// Stores `value` and returns its index.
    pub fn alloc(&mut self, value: T) -> usize {
        self.values.push(value);
        self.values.len() - 1
    }

    /// The value at `index`.
    pub fn get(&self, index: usize) -> &T {
        // SAFETY: every index handed out is in bounds, and nothing is removed.
        unsafe { self.values.get_unchecked(index) }
    }

    /// Whether this code is being interpreted.
    pub fn interpreted() -> bool {
        cfg!(miri)
    }
}

impl<T> Default for Arena<T> {
    fn default() -> Self {
        Self::new()
    }
}
