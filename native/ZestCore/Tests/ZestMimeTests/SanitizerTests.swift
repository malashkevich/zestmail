import Foundation
import Testing
@testable import ZestMime

private let png = "data:image/png;base64,iVBORw0KGgo="

/// Sanitized HTML (the body + the content of <style>) and the flag of blocked remote images.
private func clean(_ html: String, allowRemote: Bool = false, inline: [String: String] = [:]) -> (html: String, blocked: Bool) {
    let policy = UrlPolicy(allowRemote: allowRemote, inlineImages: inline)
    let result = HtmlSanitizer(policy: policy).sanitize(html)
    let styles = result.styles.map { "<style>\($0)</style>" }.joined()
    return (styles + result.body + (result.bodyStyle.map { "<!--body:\($0)-->" } ?? ""), policy.blockedRemote)
}

private func hasImgSrc(_ html: String) -> Bool {
    html.contains("<img") && html.range(of: #"<img[^>]*src="#, options: .regularExpression) != nil
}

// blockedRemoteImages is set only for remote (http/https, "//") images. A relative URL will not load in the native app even after "show
// images", so there is no point in showing the button because of it.
@Suite("Sanitizer: URLs with images off")
struct SanitizeImagesOffTests {
    @Test func dropsSrcThatPointsAtAnApp() {
        let out = clean(#"<img src="/api/avatar?email=u123@tracker.example">"#)
        #expect(!out.html.contains("/api/avatar"))
        #expect(out.blocked == false)
    }

    @Test(arguments: ["/api/messages/5?folder=INBOX", "pixel.gif", "../x.png", "//tracker.example/p.gif",
                      " \t/x", "https:/api/x", "javascript:alert(1)", "data:text/html,<script>alert(1)</script>",
                      "https://tracker.example/p.gif", "HTTPS://TRACKER.EXAMPLE/P.GIF", "\\\\tracker.example/p.gif"])
    func dropsRelativeSchemeRelativeAndHidden(_ src: String) {
        #expect(!hasImgSrc(clean("<img src=\"\(src)\">").html))
    }

    @Test func remoteImageSetsBlocked() {
        #expect(clean(#"<img src="https://tracker.example/p.gif">"#).blocked)
        #expect(clean(#"<img src="//tracker.example/p.gif">"#).blocked)
        #expect(clean(#"<img src=" https://tracker.example/p.gif">"#).blocked)
    }

    @Test func keepsDataAndResolvesCid() {
        let out = clean(#"<img src="\#(png)"><img src="cid:logo@x">"#, inline: ["logo@x": "data:image/gif;base64,R0lG"])
        #expect(out.html.contains(png))
        #expect(out.html.contains("data:image/gif;base64,R0lG"))
        #expect(!out.html.contains("cid:"))
        #expect(out.blocked == false)
    }

    @Test func unknownCidIsDroppedWithoutBlocking() {
        let out = clean(#"<img src="cid:missing@x">"#)
        #expect(!hasImgSrc(out.html))
        #expect(out.blocked == false)
    }

    @Test func checksEverySrcsetCandidate() {
        let out = clean(#"<img srcset="/x 1x, \#(png) 2x">"#)
        #expect(!out.html.contains("/x 1x"))
        #expect(out.html.contains(#"srcset="\#(png) 2x""#))
        #expect(!clean(#"<img srcset="/a 1x, b.png 2x">"#).html.contains("srcset"))
        let remote = clean(#"<img srcset="https://t.example/a.png 1x, \#(png) 2x">"#)
        #expect(remote.blocked)
        #expect(!remote.html.contains("t.example"))
    }

    @Test func dropsBackgroundThatIsNotEmbedded() {
        #expect(!clean(#"<table background="/x"><tr><td>a</td></tr></table>"#).html.contains("background="))
        #expect(!clean(#"<td background="https://t.example/bg.png">a</td>"#).html.contains("background="))
        #expect(clean(#"<table background="\#(png)"><tr><td>a</td></tr></table>"#).html.contains("background=\"\(png)\""))
    }

    @Test func replacesCssUrlsInStyleAttributes() {
        let out = clean(#"<div style="background:url(/x)">a</div>"#)
        #expect(!out.html.contains("/x"))
        #expect(out.html.contains("background:none"))
        #expect(clean(#"<div style="background:url('\#(png)')">a</div>"#).html.contains(png))
        #expect(clean(#"<div style="background:url(https://t.example/x.png)">a</div>"#).blocked)
    }

    @Test func replacesUrlsInStyleElementWithEscapesAndImageSet() {
        let html = clean(#"<style>.a{background:url('relative.png')}.b{background:u\72l(/y)}.c{background:image-set("/z.png" 1x)}.d{background:url(\#(png))}</style><p>a</p>"#).html
        #expect(!html.contains("relative.png"))
        #expect(!html.contains("/y"))
        #expect(!html.contains("/z.png"))
        #expect(html.contains(png))
    }
}

@Suite("Sanitizer: URLs with images on")
struct SanitizeImagesOnTests {
    @Test func keepsRemoteImagesButDropsRelativeOnes() {
        let out = clean(#"<img src="https://cdn.example/a.png"><img src="/api/avatar?email=a@b.c"><div style="background:url(/x)">a</div>"#, allowRemote: true)
        #expect(out.html.contains("https://cdn.example/a.png"))
        #expect(!out.html.contains("/api/avatar"))
        #expect(!out.html.contains("url(/x)"))
        #expect(out.blocked == false)
    }

    @Test func schemeRelativeBecomesHttps() {
        let out = clean(#"<img src="//cdn.example/a.png">"#, allowRemote: true)
        #expect(out.html.contains(#"src="https://cdn.example/a.png""#))
    }

    @Test func remoteCssUrlKept() {
        let out = clean(#"<div style="background:url(https://cdn.example/bg.png)">a</div>"#, allowRemote: true)
        #expect(out.html.contains("https://cdn.example/bg.png"))
    }
}

@Suite("Sanitizer: active content")
struct SanitizeActiveContentTests {
    @Test func scriptsAndTheirContentGo() {
        let out = clean("<p>a</p><script>alert('x')</script><SCRIPT src=//evil.example/x.js></SCRIPT><p>b</p>").html
        #expect(out == "<p>a</p><p>b</p>")
    }

    @Test func eventHandlersGo() {
        let out = clean(#"<p onclick="alert(1)" OnMouseOver='x()'>a</p><img src="\#(png)" onerror=alert(1)><body onload="x()">"#).html
        #expect(!out.lowercased().contains("on"))
        #expect(!out.contains("alert"))
    }

    @Test(arguments: ["javascript:alert(1)", "JaVaScRiPt:alert(1)", " javascript:alert(1)", "java\tscript:alert(1)",
                      "jav&#x61;script:alert(1)", "jav&#97;script:alert(1)", "&#106;avascript:alert(1)",
                      "javascript&colon;alert(1)", "vbscript:msgbox(1)", "data:text/html;base64,PHNjcmlwdD4=",
                      "file:///etc/passwd", "cid:x@y", "/relative/path", "about:blank"])
    func dangerousLinksLoseHref(_ href: String) {
        let out = clean("<a href=\"\(href)\">x</a>").html
        #expect(!out.contains("href"))
        #expect(out.contains(">x</a>"))
    }

    @Test func goodLinksKeepHrefAndGetRel() {
        let out = clean(##"<a href="https://example.org/a?b=1&amp;c=2">x</a><a href="mailto:a@b.c">m</a><a href="#top">t</a><a href="tel:+123">p</a>"##).html
        #expect(out.contains(#"href="https://example.org/a?b=1&amp;c=2" rel="noopener noreferrer""#))
        #expect(out.contains(#"href="mailto:a@b.c""#))
        #expect(out.contains(##"href="#top""##))
        #expect(out.contains(#"href="tel:+123""#))
        #expect(!out.contains("target"))
    }

    @Test func documentLevelTagsGo() {
        let out = clean(#"<head><meta http-equiv="refresh" content="0;url=https://evil.example/"><base href="https://evil.example/"><link rel="stylesheet" href="https://evil.example/x.css"><title>T</title></head><p>x</p>"#).html
        #expect(out == "<p>x</p>")
    }

    @Test func framesObjectsAndFormsGo() {
        let html = #"""
        <iframe src="https://evil.example/">fallback</iframe><frameset><frame src="x"></frameset>
        <object data="x.swf"><param name="a" value="b"></object><embed src="x.swf"><applet code="x"></applet>
        <form action="https://evil.example/" method="post"><input name="p" value="v"><button formaction="https://e/">Go</button><select><option>o</option></select><textarea>t</textarea></form>
        """#
        let out = clean(html).html
        for bad in ["iframe", "frame", "object", "param", "embed", "applet", "form", "input", "button", "select", "option", "textarea", "evil", "action"] {
            #expect(!out.contains(bad), "\(bad) leaked: \(out)")
        }
        #expect(out.contains("Go"))
        #expect(!out.contains("fallback"))
    }

    @Test func svgAndMathGoWithContent() {
        let out = clean(#"<svg><script>alert(1)</script><a xlink:href="javascript:alert(1)"><text>t</text></a></svg><math><mi>x</mi></math><p>ok</p>"#).html
        #expect(out == "<p>ok</p>")
    }

    @Test func noscriptTemplateAndTextareaContentGo() {
        let out = clean("<noscript><p>enable js</p></noscript><template><img src=x></template><p>ok</p>").html
        #expect(out == "<p>ok</p>")
    }

    @Test func importsAreRemoved() {
        let out = clean(#"<style>@import url(https://evil.example/a.css); @import "https://evil.example/b.css"; @\69mport 'c.css'; p{color:red}</style>"#)
        #expect(!out.html.contains("evil"))
        #expect(!out.html.contains("c.css"))
        #expect(!out.html.lowercased().contains("import"))
        #expect(out.html.contains("p{color:red}"))
        #expect(out.blocked)
    }

    @Test func cssExpressionsAndEscapedUrlsGo() {
        let out = clean(#"<div style="width:expression(alert(1)); background:U\52L(https://t.example/x)">a</div>"#)
        #expect(!out.html.contains("alert"))
        #expect(!out.html.contains("t.example"))
        #expect(out.blocked)
        let commented = clean(#"<div style="background:url/**/(https://t.example/x)">a</div>"#).html
        #expect(!commented.contains("t.example") || !commented.contains("url("))
    }

    @Test func styleCannotCloseItsElement() {
        let result = HtmlSanitizer(policy: UrlPolicy(allowRemote: false, inlineImages: [:]))
            .sanitize(#"<style>p{content:"</style><script>alert(1)</script>"}</style><p>x</p>"#)
        #expect(result.styles.allSatisfy { !$0.contains("<") })
        #expect(!result.body.contains("script"))
    }

    @Test func tokenizerTricksDoNotLeakTags() {
        let cases = [
            "<scr<script>ipt>alert(1)</script>",
            "<!--<script>-->alert(1)<!--</script>-->",
            "<img src=\"x\" alt=\"\"><script>alert(1)</script>",
            "<<script>script>alert(1)</script>",
            "<img/src=x/onerror=alert(1)>",
            "<a href=\"https://ok.example\" \"onclick=alert(1)\">x</a>",
            "<div title=\"a\" style='x:\"' onclick=\"alert(1)\">a</div>",
            "<p>unclosed <img src=\"javascript:alert(1)",
            "</p onclick=alert(1)><p>",
            "<?xml version=\"1.0\"?><p>a</p>",
            "<![CDATA[<script>alert(1)</script>]]>",
        ]
        for html in cases {
            let out = clean(html).html
            #expect(!out.lowercased().contains("<script"), "\(html) → \(out)")
            #expect(out.range(of: #"\son\w+="#, options: [.regularExpression, .caseInsensitive]) == nil, "\(html) → \(out)")
            #expect(!out.lowercased().contains("javascript:"), "\(html) → \(out)")
        }
    }

    @Test func attributeValuesAreReEscaped() {
        let out = clean(#"<p title='say "hi" & <bye>'>x</p>"#).html
        #expect(out == #"<p title="say &quot;hi&quot; &amp; &lt;bye&gt;">x</p>"#)
    }

    @Test func textIsReEscapedAndEntitiesDecodedOnce() {
        #expect(clean("<p>a &lt;b&gt; &amp;amp; &copy; &unknown; 5 > 3</p>").html == "<p>a &lt;b&gt; &amp;amp; © &amp;unknown; 5 &gt; 3</p>")
    }

    @Test func unbalancedMarkupIsClosed() {
        #expect(clean("<div><p>a<b>b</div>c</i>").html == "<div><p>a<b>b</b></p></div>c")
        #expect(clean("<ul><li>a<li>b</ul>").html == "<ul><li>a</li><li>b</li></ul>")
        #expect(clean("<table><tr><td>a<td>b<tr><td>c</table>").html == "<table><tr><td>a</td><td>b</td></tr><tr><td>c</td></tr></table>")
    }

    @Test func unknownTagsKeepTheirText() {
        #expect(clean("<o:p>office</o:p><custom-el a=1>c</custom-el>").html == "officec")
    }

    @Test func bodyAttributesMoveToStyle() {
        let out = clean(##"<body bgcolor="#fafafa" text="red; x:url(y)" style="margin:0" onload="x()"><p>a</p></body>"##).html
        #expect(out.contains("<!--body:background-color: #fafafa; margin:0-->"))
        #expect(!out.contains("url(y)"))
    }

    @Test func darkModeSupportIsDetected() {
        let policy = UrlPolicy(allowRemote: false, inlineImages: [:])
        #expect(HtmlSanitizer(policy: policy).sanitize(#"<meta name="color-scheme" content="light dark"><p>a</p>"#).supportsDarkMode)
        #expect(HtmlSanitizer(policy: policy).sanitize("<style>@media (prefers-color-scheme: dark) { p { color: white } }</style>").supportsDarkMode)
        #expect(!HtmlSanitizer(policy: policy).sanitize("<p>a</p>").supportsDarkMode)
    }
}
