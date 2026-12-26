import Foundation
import NIOHTTP1
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The page where the owner approves a client. It is drawn as a throwing field seen from above: the pale circle is this
/// computer, each arc is one more thing the client may reach, and the flag stands where the access lands. No script, no
/// outside files.
enum MCPConsentPage {
    struct Access: Sendable {
        /// Nearest first.
        var reaches: [(title: String, detail: String)]
    }

    static func consent(_ status: HTTPResponseStatus, client: String, redirect: MCPRedirect, access: Access,
                        fields: [(String, String)], error: String?) -> RemoteServer.Response {
        let reaches = access.reaches.enumerated().map { index, reach in
            "<li class=\"reach r\(index + 1)\"><strong>\(escape(reach.title))</strong><span>\(breakable(reach.detail))</span></li>"
        }.joined()
        let hidden = fields.map { "<input type=\"hidden\" name=\"\(escape($0.0))\" value=\"\(escape($0.1))\">" }.joined()
        let caution = switch redirect.kind {
        case .web: ""
        case .loopback: "<p class=\"caution\">Access goes to a program on the computer you are using now. Allow it only if you just started this from that program.</p>"
        case .app: "<p class=\"caution\">Access goes to whichever app on this device opens <code class=\"address\">\(breakable(redirect.text))</code>. Allow it only if you just started this from that app.</p>"
        }
        let problem = error.map { "<p class=\"error\" id=\"problem\" role=\"alert\">\(escape($0))</p>" } ?? ""
        return page(status, title: "Connect \(client) to Yeet", body: """
        <section class="field" aria-label="What it can reach">
        <div class="landing"><i class="flag" aria-hidden="true"></i><span>Access lands at</span><strong>\(breakable(redirect.place))</strong></div>
        <ol>\(reaches)</ol>
        </section>
        <section class="circle"><div class="stand">
        <h1><b>\(escape(client))</b> wants to use Yeet on this computer</h1>
        \(caution)
        <form method="post" action="/oauth/authorize">\(hidden)
        <input type="text" name="username" value="yeet" autocomplete="username" hidden>
        <label for="key">Access key</label>
        <input id="key" name="key" type="password" autocomplete="current-password" autocapitalize="off" spellcheck="false" required\(error == nil ? "" : " aria-invalid=\"true\" aria-describedby=\"problem\"")>
        \(problem)
        <div class="actions"><button name="decision" value="allow">Allow access</button><button class="quiet" name="decision" value="deny" formnovalidate>Decline</button></div>
        </form>
        <p class="note"><code>yeet mcpserver</code> printed the key when it first started, unless you chose your own. To take access back later, run <code>yeet mcpserver revoke</code>.</p>
        </div></section>
        """)
    }

    /// A sign-in that cannot continue and must not be sent anywhere.
    static func problem(_ status: HTTPResponseStatus, _ title: String, _ message: String) -> RemoteServer.Response {
        page(status, title: title, extraPolicy: "; form-action 'none'", body: """
        <section class="field" aria-hidden="true"><ol><li class="reach r1"></li><li class="reach r2"></li><li class="reach r3"></li></ol></section>
        <section class="circle"><div class="stand"><h1>\(escape(title))</h1><p>\(escape(message))</p></div></section>
        """)
    }

    /// The consent page sets no `form-action`: browsers apply it to every redirect after the form, so an app's callback that
    /// passes the visitor on to another host would be blocked, with the code already spent.
    private static func page(_ status: HTTPResponseStatus, title: String, extraPolicy: String = "", body: String) -> RemoteServer.Response {
        var response = RemoteServer.Response(status: status)
        response.body = Array("""
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><title>\(escape(title))</title><style>\(style)</style></head><body><main>\(body)</main></body></html>
        """.utf8)
        response.headers.add(name: "Content-Type", value: "text/html; charset=utf-8")
        response.secure(api: true)
        response.headers.add(name: "Content-Security-Policy", value:
            "default-src 'none'; style-src 'sha256-\(styleHash)'; frame-ancestors 'none'; base-uri 'none'\(extraPolicy)")
        response.headers.add(name: "X-Frame-Options", value: "DENY")
        return response
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }

    /// Escaped, with places to wrap inside paths and host names.
    private static func breakable(_ text: String) -> String {
        escape(text).replacingOccurrences(of: "/", with: "<wbr>/").replacingOccurrences(of: ".", with: "<wbr>.")
            .replacingOccurrences(of: " <wbr>/", with: " /").replacingOccurrences(of: ":<wbr>/<wbr>/", with: "://")
    }

    private static let styleHash = Data(SHA256.hash(data: Data(style.utf8))).base64EncodedString()

    private static let style = """
    :root{--grass:#1d6a3f;--mown:#23754a;--line:#f4f1e4;--pad:#efe9d8;--ink:#17211a;--soft:#4c574e;--flag:#c9350f;--on-flag:#fff;--edge:#7d8577}
    @media(prefers-color-scheme:dark){:root{--grass:#07150e;--mown:#0b1e14;--line:#c9d8c4;--pad:#26382d;--ink:#f1eedf;--soft:#b3beb0;--flag:#ff7a45;--on-flag:#1d0a02;--edge:#8c9c8f}}
    *{box-sizing:border-box;margin:0}
    html{background:var(--grass);color:var(--ink);font:16px/1.45 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;-webkit-text-size-adjust:100%}
    h1{font:800 clamp(2rem,1.2rem + 2.4vw,3.5rem)/1.02 "Avenir Next Condensed","HelveticaNeue-CondensedBold","Roboto Condensed","Arial Narrow",system-ui,sans-serif;letter-spacing:-.01em;text-wrap:balance;overflow-wrap:anywhere}
    h1 b{color:var(--flag);font-weight:inherit}
    ol{list-style:none;padding:0}
    .stand>*+*{margin-top:1.1rem}
    .caution{border-left:3px solid var(--flag);padding-left:.75rem}
    .note{color:var(--soft);font-size:.875rem}
    code{font:.95em ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;white-space:nowrap}
    code.address{white-space:normal;overflow-wrap:anywhere}
    label{display:block;font-weight:650;margin-bottom:.35rem}
    #key{width:100%;height:48px;padding:0 .85rem;font:inherit;color:inherit;background:transparent;border:2px solid var(--edge);border-radius:4px}
    #key[aria-invalid]{border-color:var(--flag)}
    .error{color:var(--flag);font-weight:600;margin-top:.4rem}
    .actions{display:flex;flex-wrap:wrap;gap:.5rem;margin-top:1rem}
    button{min-height:48px;padding:0 1.35rem;font:inherit;font-weight:650;border-radius:4px;border:2px solid var(--flag);background:var(--flag);color:var(--on-flag);cursor:pointer}
    button.quiet{background:transparent;border-color:transparent;color:inherit;text-decoration:underline;text-underline-offset:.2em}
    button:hover{filter:brightness(1.08)}
    :focus-visible{outline:3px solid var(--ink);outline-offset:3px}
    .landing,.reach{color:var(--line)}
    .landing span,.reach span{display:block;font-size:.875rem}
    .landing strong,.reach strong{display:block;overflow-wrap:anywhere;line-height:1.2}
    .landing strong{font-size:1.125rem}
    .reach span{overflow-wrap:anywhere}
    .flag{display:block;width:3px;height:44px;background:var(--line);position:relative}
    .flag:after{content:"";position:absolute;left:3px;top:0;border-left:26px solid var(--flag);border-top:9px solid transparent;border-bottom:9px solid transparent}
    @media(max-width:1199px),(max-height:619px){
    main{min-height:100vh;display:flex;flex-direction:column;overflow:hidden}
    .field{padding:20px 24px 0;text-align:center}
    .landing{padding-bottom:18px}.flag{margin:0 auto 6px}
    ol{display:flex;flex-direction:column-reverse}
    .reach{position:relative;padding:18px 0 14px}
    .reach span{max-width:22rem;margin:0 auto}
    .reach:before,.circle:before{content:"";position:absolute;left:50%;top:0;width:max(210vw,1100px);aspect-ratio:1;transform:translateX(-50%);border-radius:50%}
    .reach:before{border:2px solid var(--line)}
    .reach>*{position:relative}
    .circle{position:relative;flex:1;padding:44px 24px 32px}
    .circle:before{background:var(--pad);height:200vh;aspect-ratio:auto;border-radius:50% 50% 0 0/max(105vw,550px) max(105vw,550px) 0 0}
    .stand{position:relative;max-width:30rem;margin:0 auto}
    }
    @media(min-width:1200px) and (min-height:620px){
    main{--d:max(760px,108vh);--x:calc(var(--d)*.27);--edge-x:calc(var(--x) + var(--d)/2);--band:calc((100vw - var(--edge-x))/4);position:relative;height:100vh;min-height:620px;overflow:hidden}
    main:before,main:after{content:"";position:absolute;left:var(--x);top:50%;width:150vw;height:2px;background:var(--line);transform-origin:0 50%;transform:rotate(-20deg)}
    main:after{transform:rotate(20deg)}
    .circle{position:absolute;z-index:1;left:calc(var(--x) - var(--d)/2);top:calc(50% - var(--d)/2);width:var(--d);height:var(--d);border-radius:50%;background:var(--pad);display:flex;align-items:center}
    .stand{margin-left:calc(var(--d)/2 - var(--x) + 56px);width:min(33rem,calc(var(--edge-x) - 150px))}
    .reach{position:absolute;top:50%;left:calc(var(--edge-x) + var(--band)*var(--n));width:var(--band);padding:0 20px;transform:translateY(-50%)}
    .r1{--n:0}.r2{--n:1}.r3{--n:2}
    .reach:before{content:"";position:absolute;z-index:-1;border:2px solid var(--line);border-radius:50%;--r:calc(var(--d)/2 + var(--band)*(var(--n) + 1));width:calc(var(--r)*2);height:calc(var(--r)*2);right:-1px;top:calc(50% - var(--r))}
    .landing{position:absolute;top:50%;left:calc(var(--edge-x) + var(--band)*3);width:var(--band);padding:0 20px;transform:translateY(-44px)}
    .flag{position:absolute;left:20px;bottom:calc(100% + 6px)}
    }
    @media(forced-colors:active){.flag{background:CanvasText}}
    """
}
