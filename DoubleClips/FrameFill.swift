import CoreGraphics

/// A picture inside a frame of another shape: a template's clip keeps its own frame (width x height) when somebody puts their media
/// in it, and the picture is cut to fill that frame instead of growing over the rest of the canvas. The clip remembers the media's
/// size (`mediaWidth`, `mediaHeight`); 0 = the frame has the picture's own shape, as always. The clip's crop (CropBox.swift) works on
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
}

extension EditingView.Clip {
    var frameFill: FrameFill {
        guard type == .video || type == .image else { return FrameFill() }
        return FrameFill(mediaWidth: mediaWidth, mediaHeight: mediaHeight, width: width, height: height)
    }

    /// Width / height of the clip's own picture, whatever the shape of its frame.
    var pictureAspect: Double {
        if mediaWidth > 0, mediaHeight > 0 { return Double(mediaWidth) / Double(mediaHeight) }
        return width > 0 && height > 0 ? Double(width) / Double(height) : 16.0 / 9.0
    }
}

extension EditingView.VideoProperties {
    /// The crop on a picture drawn `pw` x `ph` (only its shape matters for what shows).
    func cropBox(pw: Double, ph: Double, fill: FrameFill) -> CropBox {
        CropBox(pw: pw, ph: ph, fillX: Double(fill.x), fillY: Double(fill.y), zoom: Double(valueCropZoom), ratio: Double(valueCropRatio),
                rot: Double(valueCropRot), panX: Double(valueCropPanX), panY: Double(valueCropPanY))
    }
}
