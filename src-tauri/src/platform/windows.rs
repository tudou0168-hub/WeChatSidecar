use super::*;
// Keep platform-specific handles inside this module. A future Windows.Graphics.Capture
// implementation emits the same Snapshot payload via crate::publish.
impl WindowReader for Desktop {
    fn control(_: WebviewWindow, _: i32, _: i32, _: i32) -> Result<(), String> {
        Err("Windows 窗口读取尚未实现。".into())
    }
}
