// Build with make TUI=examples/pulse.zig. Remove either function to keep
// Rhun's default for that part. The renderer runs only on wide, animated TTYs.
pub fn animation(canvas: anytype, frame: anytype, y: usize, width: usize) void {
    const tick: usize = @intFromFloat(frame.elapsed * 12);
    canvas.ink(frame.skin.color[y]);
    for (0..width) |x| {
        const distance = (tick + width - x) % width;
        if (distance == y) {
            canvas.glyph("◆", "*");
        } else if (distance > y and distance < y + 5) {
            canvas.glyph("·", ".");
        } else canvas.spaces(1);
    }
}

pub fn layout(canvas: anytype, frame: anytype) void {
    canvas.header(frame);
    canvas.row();
    canvas.row();
    canvas.ink(frame.skin.color[0]);
    canvas.text("Step  ");
    canvas.phase(frame);
    canvas.reset();
    canvas.row();
    canvas.progress(frame);
    canvas.row();
    canvas.details(frame);
}
