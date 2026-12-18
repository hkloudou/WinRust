//! UTF-16 length rules, kept free of Win32 imports so they can be tested anywhere.

/// Bytes of a UNICODE_STRING that form whole `u16` units: an odd trailing byte is not part of any unit.
pub(crate) fn whole_units(bytes: usize) -> usize {
    bytes & !1
}

/// (bytes of text in whole units, buffer address) of a raw UNICODE_STRING read from a process whose pointers are `ptr` bytes:
/// len u16, max u16, padding up to `ptr`, then the buffer pointer (16 bytes on x64, 8 on x86).
pub(crate) fn unicode_string(us: &[u8], ptr: usize) -> Option<(usize, u64)> {
    let mut buf = [0u8; 8];
    buf.get_mut(..ptr)?.copy_from_slice(us.get(ptr..2 * ptr)?);
    Some((whole_units(u16::from_le_bytes(us.get(..2)?.try_into().ok()?) as usize), u64::from_le_bytes(buf)))
}

#[cfg(test)]
mod tests {
    use super::{unicode_string, whole_units};

    #[test]
    fn unicode_string_of_both_pointer_sizes() {
        let x64 = [7, 0, 8, 0, 0, 0, 0, 0, 0x10, 0x32, 0x54, 0x76, 0x98, 0, 0, 0];
        assert_eq!(unicode_string(&x64, 8), Some((6, 0x98_7654_3210)));
        let x86 = [6, 0, 8, 0, 0x10, 0x32, 0x54, 0x76];
        assert_eq!(unicode_string(&x86, 4), Some((6, 0x7654_3210)));
        assert_eq!(unicode_string(&x86, 8), None);
        assert_eq!(unicode_string(&x64, 16), None);
    }

    #[test]
    fn odd_byte_lengths_keep_only_whole_units() {
        assert_eq!(whole_units(0), 0);
        assert_eq!(whole_units(2), 2);
        assert_eq!(whole_units(3), 2);
        assert_eq!(whole_units(5), 4);
        assert_eq!(whole_units(16), 16);
    }
}
