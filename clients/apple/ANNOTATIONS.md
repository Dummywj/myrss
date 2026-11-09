# Reader images and annotations

The article's Chinese body (including Haiku 总结) is isolated in `#content`; the native lead and title are excluded from annotation anchors. Anchor offsets count Unicode scalars to match server character offsets, and DOM ranges convert them to UTF-16. Offsets are verified against the quote, then a unique quote with prefix/suffix is used as fallback. Ambiguous or orphaned anchors remain in 注释 without drawing a mark.

Select Chinese text to reveal 下划线 / 高亮 / 注释 above the date bar. The first two save immediately; 注释 opens the editor with yellow highlight selected. Tap a mark to edit its note/style or delete it. Failed writes keep the editor and draft open with an error; Cancel explicitly discards the draft. Source-language mode has no annotation actions or marks.

The 注释 toolbar button opens newest-first notes. From a reader it defaults to 仅此文章; disable that filter to browse all notes. Select a note to open its article and scroll to the anchor. The context menu also edits notes, including orphaned ones. Orphaned notes open the editor when selected.

Click an image, including a linked image, to open the viewer. It uses `ImageSchemeHandler` and `APIClient.imageData` with the `w` variant removed, maintaining the existing authentication and cache rules. The viewer supports platform WebKit magnification, double-click/tap, drag/pan, wheel zoom, close, and Escape on Mac; iOS presents it full screen with a downward close gesture. Videos retain their existing behavior.

Runtime acceptance against the deployed annotations server, real touch/trackpad gestures, and light/dark presentation is reserved for the coordinator. No apps were installed or computer-use checks run by this worker.
