import CoreGraphics

/// A picture inside a frame of another shape: a template's clip keeps its own frame (width x height) when somebody puts their media
/// in it, and the picture is cut to fill that frame instead of growing over the rest of the canvas. The clip remembers the media's
/// size (`mediaWidth`, `mediaHeight`); 0 = the frame has the picture's own shape, as always. The clip's crop (zoom and pan) works on
/// top of it: the pan also picks which part of the cut picture shows. Same rules and JSON keys on Desktop and Android.
struct FrameFill: Equatable {
    /// How many times larger than the frame the picture is on each side once it fills it (1 = that side fits exactly).
    var x: CGFloat = 1, y: CGFloat = 1
    
    init() {}
    
    init(mediaWidth: Int, mediaHeight: Int, width: Int, height: Int) {
        guard mediaWidth > 0, mediaHeight > 0, width > 0, height > 0 else { return }
        let wider = (CGFloat(mediaWidth) / CGFloat(mediaHeight)) / (CGFloat(width) / CGFloat(height))
        if abs(wider - 1) < 0.002 { return }       // the same shape, but for rounding
        if wider > 1 { x = wider } else { y = 1 / wider }
    }
    
    /// What of the picture shows: a point p of the frame (0...1) shows the picture's (p - 0.5) / magnified + 0.5 + shift.
    struct Window { var x: CGFloat, y: CGFloat, shiftX: CGFloat, shiftY: CGFloat }
    
    func window(zoom: CGFloat, panX: CGFloat, panY: CGFloat) -> Window {
        let z = zoom > 1.0001 ? min(zoom, 20) : 1
        return Window(x: z * x, y: z * y, shiftX: max(-1, min(1, panX)) * roomX(z), shiftY: max(-1, min(1, panY)) * roomY(z))
    }
    
    /// How far the middle of the window can move to either side (a share of the picture).
    func roomX(_ zoom: CGFloat) -> CGFloat { Self.room(zoom * x) }
    func roomY(_ zoom: CGFloat) -> CGFloat { Self.room(zoom * y) }
    private static func room(_ magnified: CGFloat) -> CGFloat { magnified > 1.0001 ? 0.5 * (1 - 1 / magnified) : 0 }
}

extension EditingView.Clip {
    var frameFill: FrameFill {
        guard type == .video || type == .image else { return FrameFill() }
        return FrameFill(mediaWidth: mediaWidth, mediaHeight: mediaHeight, width: width, height: height)
    }
}
