# The index key for the cells an xfer_stride callback names on one axis:
# count cells from start, step apart.
module XferRegionKey
  def self.of (start, count, step)
    return start...start if count.zero?
    (start..start + (count - 1) * step) % step
  end
end
