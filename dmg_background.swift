import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Match the 660 x 400 Finder window and the icon centers in package.sh.
guard CommandLine.arguments.count == 2 else { exit(2) }
let width = 660, height = 400
let rgb = CGColorSpaceCreateDeviceRGB()
guard let canvas = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                             space:rgb,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
      let backdrop = CGGradient(colorSpace:rgb, colorComponents:[42,42,45,255,48,48,51,255].map{ CGFloat($0)/255 },
                                locations:[0,1], count:2) else { exit(1) }
canvas.drawLinearGradient(backdrop,start:CGPoint(x:0,y:height),end:.zero,options:[])
canvas.setLineWidth(8)
canvas.setLineCap(.round)
canvas.setLineJoin(.round)
canvas.setStrokeColor(red:200/255,green:210/255,blue:230/255,alpha:200/255)
for x: CGFloat in [319,341] {
    canvas.move(to:CGPoint(x:x-16.8,y:238))
    canvas.addLine(to:CGPoint(x:x+16.8,y:210))
    canvas.addLine(to:CGPoint(x:x-16.8,y:182))
    canvas.strokePath()
}
let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let image = canvas.makeImage(),
      let output = CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil)
else { exit(1) }
CGImageDestinationAddImage(output,image,nil)
guard CGImageDestinationFinalize(output) else { exit(1) }
