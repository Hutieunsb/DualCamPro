import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
let size = 1024
let ctx = CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
func color(_ r:CGFloat,_ g:CGFloat,_ b:CGFloat) -> CGColor { CGColor(red:r,green:g,blue:b,alpha:1) }
func circle(_ x:CGFloat,_ y:CGFloat,_ d:CGFloat,_ c:CGColor) { ctx.setFillColor(c); ctx.fillEllipse(in:CGRect(x:x,y:y,width:d,height:d)) }
ctx.setFillColor(color(0.12,0.38,0.72)); ctx.fill(CGRect(x:0,y:0,width:1024,height:1024))
ctx.setFillColor(color(0.92,0.96,1)); ctx.addPath(CGPath(roundedRect:CGRect(x:112,y:230,width:800,height:560),cornerWidth:105,cornerHeight:105,transform:nil)); ctx.fillPath()
ctx.setFillColor(color(0.92,0.96,1)); ctx.fill(CGRect(x:300,y:770,width:240,height:65))
circle(282,270,480,color(0.08,0.16,0.29))
circle(310,298,424,color(0.95,0.68,0.19))
circle(335,323,374,color(0.12,0.27,0.48))
circle(390,378,264,color(0.04,0.10,0.20))
circle(425,535,90,color(0.48,0.79,1))
circle(780,675,55,color(0.12,0.38,0.72))
let folder = URL(fileURLWithPath:"Sources/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
let dest = CGImageDestinationCreateWithURL(folder.appendingPathComponent("Icon.png") as CFURL,UTType.png.identifier as CFString,1,nil)!
CGImageDestinationAddImage(dest,ctx.makeImage()!,nil)
guard CGImageDestinationFinalize(dest) else { fatalError("Icon export failed") }
try Data(#"{"images":[{"filename":"Icon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}"#.utf8).write(to:folder.appendingPathComponent("Contents.json"))
try Data(#"{"info":{"author":"xcode","version":1}}"#.utf8).write(to:folder.deletingLastPathComponent().appendingPathComponent("Contents.json"))
