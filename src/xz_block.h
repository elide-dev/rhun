// Included immediately after the pinned XZ Embedded decoder. The XZ Index
// gives us exact block boundaries but Embedded only exports a whole-stream
// interface. Enter its normal state machine immediately after Stream Header
// and require it to consume exactly one Block, including Padding and Check.
int rhun_interrupted(void);
bool archive_xz_block(uint8_t, const uint8_t *, size_t, uint8_t *, size_t);
bool archive_xz_block(uint8_t check, const uint8_t *data, size_t unpadded,
                      uint8_t *out, size_t size) {
  // XZ_SINGLE uses out for the LZMA2 dictionary, so the batch output
  // limit also bounds dictionary memory across all workers.
  struct xz_dec *s = xz_dec_init(XZ_SINGLE, 0);
  if (!s)
    return false;
  struct xz_buf b = {.in = data, .out = out, .out_size = size};
  s->sequence = SEQ_BLOCK_START;
  s->check_type = check;
  // Keep both pointers and the output size fixed. Expose input gradually
  // so cancellation also works in the middle of a long LZMA2 block.
  size_t padded = (unpadded + 3) & ~(size_t)3;
  bool ok = true;
  while (ok && b.in_size < padded) {
    size_t left = padded - b.in_size;
    b.in_size += left < 16384 ? left : 16384;
    ok = !rhun_interrupted() && dec_main(s, &b) == XZ_OK &&
         b.in_pos == b.in_size;
  }
  ok = ok && s->sequence == SEQ_BLOCK_START && b.out_pos == size &&
       s->block.count == 1 && s->block.hash.unpadded == unpadded &&
       s->lzma2->dict.size <= (64 << 20);
  xz_dec_end(s);
  return ok;
}
