#if canImport(PDFKit) && canImport(ImageIO)
import PDFKit
import Foundation
import ImageIO
import Testing
@testable import PicoDocs

struct AuthoringPhotoTests {
    @Test func portraitPhoto() throws {
        func context(_ w: Int, _ h: Int) throws -> CGContext {
            try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: 4*w, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        }
        let ctx = try context(80,40)
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x:0,y:0,width:40,height:40))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x:40,y:0,width:40,height:40))
        let bytes = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        let image = try #require(ctx.makeImage())
        CGImageDestinationAddImage(writer,image,[kCGImagePropertyOrientation:6] as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        let assets: Authoring.Assets = ["phone": .init(bytes as Data)]
        #expect(try Authoring.media(assets)["phone"]?.ratio == 0.5)
        let deck = Authoring.Presentation([.init("",layout:.blank,
            image:.init("phone",frame:.init(0,0,200,200)))])
        let data = try Authoring.pdf(presentation:deck,assets:assets)
        let pdf = try #require(PDFDocument(data:data))
        let page = try #require(pdf.page(at:0)?.pageRef)
        let output = try context(960,540)
        output.drawPDFPage(page)
        let pixels = try #require(output.data?.assumingMemoryBound(to: UInt8.self))
        let top = 4*(960*50+100), bottom = 4*(960*150+100)
        #expect(pixels[top] > 200 && pixels[top+2] < 60)
        #expect(pixels[bottom] < 60 && pixels[bottom+2] > 200)
    }
}
#endif
