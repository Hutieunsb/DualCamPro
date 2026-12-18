import AppKit
let size = 1024
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
NSColor(calibratedRed: 0.055, green: 0.075, blue: 0.11, alpha: 1).setFill()
NSBezierPath(rect: NSRect(x:0,y:0,width:1024,height:1024)).fill()
func circle(_ x: CGFloat,_ y: CGFloat,_ d: CGFloat,_ color: NSColor) { color.setFill(); NSBezierPath(ovalIn:NSRect(x:x,y:y,width:d,height:d)).fill() }
let gold = NSColor(calibratedRed:1,green:0.76,blue:0.25,alpha:1)
circle(172,300,680,gold)
circle(197,325,630,NSColor(calibratedWhite:0.13,alpha:1))
circle(257,385,510,NSColor(calibratedRed:0.15,green:0.24,blue:0.34,alpha:1))
circle(327,455,370,NSColor(calibratedRed:0.07,green:0.12,blue:0.2,alpha:1))
circle(390,620,110,NSColor(calibratedRed:0.45,green:0.7,blue:0.9,alpha:1))
let label = "0.5  •  3" as NSString
let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:90,weight:.semibold),.foregroundColor:gold]
let bounds = label.size(withAttributes:attrs)
label.draw(at:NSPoint(x:(1024-bounds.width)/2,y:140),withAttributes:attrs)
NSGraphicsContext.restoreGraphicsState()
let folder = URL(fileURLWithPath:"Sources/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
try bitmap.representation(using:NSBitmapImageRep.FileType.png,properties:[:])!.write(to:folder.appendingPathComponent("Icon.png"))
try Data(#"{"images":[{"filename":"Icon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}"#.utf8).write(to:folder.appendingPathComponent("Contents.json"))
try Data(#"{"info":{"author":"xcode","version":1}}"#.utf8).write(to:folder.deletingLastPathComponent().appendingPathComponent("Contents.json"))
