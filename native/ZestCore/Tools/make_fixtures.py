#!/usr/bin/env python3
"""Generates .eml samples for ZestMimeTests with CRLF and the needed encodings."""
import base64, quopri, sys, os, urllib.parse

OUT = sys.argv[1]
os.makedirs(OUT, exist_ok=True)

PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
PDF = b"%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n"

def b64(data, width=76):
    s = base64.b64encode(data).decode()
    return "\n".join(s[i:i+width] for i in range(0, len(s), width))

def qp(text, charset):
    return quopri.encodestring(text.encode(charset)).decode("ascii")

def ew_b(text, charset):
    return "=?%s?B?%s?=" % (charset, base64.b64encode(text.encode(charset)).decode())

def ew_q(text, charset):
    raw = text.encode(charset)
    out = ""
    for byte in raw:
        c = chr(byte)
        if c == " ":
            out += "_"
        elif c.isalnum() and byte < 128:
            out += c
        else:
            out += "=%02X" % byte
    return "=?%s?Q?%s?=" % (charset, out)

def write(name, text, extra=b""):
    """text is the ASCII part of the message with \n, converted to CRLF; extra is bytes as is (already with CRLF)."""
    data = text.replace("\r\n", "\n").replace("\n", "\r\n").encode("ascii") + extra
    with open(os.path.join(OUT, name), "wb") as f:
        f.write(data)

# 1. multipart/alternative: text in quoted-printable, HTML in base64, subject and name in RFC 2047 (UTF-8).
html1 = "<html><body><p>Привет, <b>мир</b>!</p><p>Цена: 100&nbsp;€</p></body></html>"
text1 = "Привет, мир!\nЦена: 100 € — подробности на https://example.org/info.\n"
write("alternative.eml", f"""From: {ew_q("Анна Смирнова", "utf-8")} <anna@example.org>
To: Bob Example <bob@example.com>, carol@example.com
Cc: {ew_b("Дмитрий", "utf-8")} <dima@example.net>
Subject: {ew_b("Привет, мир — тест", "utf-8")}
Date: Mon, 21 Dec 2026 10:15:00 +0300
Message-ID: <alt-1@example.org>
In-Reply-To: <parent@example.org>
References: <root@example.org> <parent@example.org>
MIME-Version: 1.0
Content-Type: multipart/alternative; boundary="ALT-BOUNDARY"

This is a multi-part message in MIME format.

--ALT-BOUNDARY
Content-Type: text/plain; charset=utf-8
Content-Transfer-Encoding: quoted-printable

{qp(text1, "utf-8")}
--ALT-BOUNDARY
Content-Type: text/html; charset=utf-8
Content-Transfer-Encoding: base64

{b64(html1.encode("utf-8"))}
--ALT-BOUNDARY--
""")

# 2. multipart/mixed: text + PDF + a text attachment.
write("mixed-attachments.eml", f"""From: Bob Example <bob@example.com>
To: anna@example.org
Subject: Invoice attached
Date: Tue, 22 Dec 2026 09:00:00 +0000
Message-ID: <mixed-1@example.com>
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="MIX"

--MIX
Content-Type: text/plain; charset=us-ascii

Please find the invoice attached.

--MIX
Content-Type: application/pdf; name="invoice.pdf"
Content-Disposition: attachment; filename="invoice.pdf"
Content-Transfer-Encoding: base64

{b64(PDF)}
--MIX
Content-Type: text/plain; charset=utf-8; name="notes.txt"
Content-Disposition: attachment; filename="notes.txt"
Content-Transfer-Encoding: base64

{b64("заметки".encode("utf-8"))}
--MIX--
""")

# 3. multipart/related with a cid image inside mixed; one image with a Content-ID is not used in the HTML.
html3 = '<html><body><p>Logo:</p><img src="cid:logo@zestmail" alt="logo"><p>Bye</p></body></html>'
write("related-cid.eml", f"""From: news@example.com
To: anna@example.org
Subject: Newsletter
Date: Wed, 23 Dec 2026 12:00:00 +0100
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="OUTER"

--OUTER
Content-Type: multipart/related; boundary="REL"; type="multipart/alternative"

--REL
Content-Type: multipart/alternative; boundary="ALT"

--ALT
Content-Type: text/plain; charset=utf-8

Logo: [logo] Bye

--ALT
Content-Type: text/html; charset=utf-8
Content-Transfer-Encoding: quoted-printable

{qp(html3, "utf-8")}
--ALT--

--REL
Content-Type: image/png; name="logo.png"
Content-ID: <logo@zestmail>
Content-Disposition: inline; filename="logo.png"
Content-Transfer-Encoding: base64

{b64(PNG)}
--REL--

--OUTER
Content-Type: image/png
Content-ID: <unused@zestmail>
Content-Disposition: attachment; filename="photo.png"
Content-Transfer-Encoding: base64

{b64(PNG)}
--OUTER--
""")

# 4. koi8-r: subject and name in RFC 2047, the body is 8bit in koi8-r.
body4 = "Добрый день!\r\nЭто письмо в кодировке KOI8-R.\r\n".encode("koi8-r")
write("koi8r.eml", f"""From: {ew_q("Иван Петров", "koi8-r")} <ivan@example.ru>
To: anna@example.org
Subject: {ew_b("Отчёт за квартал", "koi8-r")}
Date: Thu, 24 Dec 2026 08:30:00 +0300
MIME-Version: 1.0
Content-Type: text/plain; charset=koi8-r
Content-Transfer-Encoding: 8bit

""", body4)

# 5. windows-1251: subject in Q encoding, HTML in quoted-printable without a text part.
html5 = "<html><head><style>body{margin:0}</style></head><body><h2>Счёт №42</h2><p>Сумма: <b>1&nbsp;500 ₽</b></p></body></html>"
html5_bytes = html5.replace("₽", "&#8381;").encode("windows-1251")
write("windows1251.eml", f"""From: {ew_b("Бухгалтерия", "windows-1251")} <buh@example.ru>
To: anna@example.org
Subject: {ew_q("Счёт на оплату", "windows-1251")}
Date: Fri, 25 Dec 2026 14:00:00 +0300
MIME-Version: 1.0
Content-Type: text/html; charset="windows-1251"
Content-Transfer-Encoding: quoted-printable

{quopri.encodestring(html5_bytes).decode("ascii")}
""")

# 6. An attached message/rfc822 (without a file name) and a second one with a name.
inner_subject = ew_b("Исходное письмо", "utf-8")
write("attached-message.eml", f"""From: anna@example.org
To: bob@example.com
Subject: Fwd: original
Date: Sat, 26 Dec 2026 11:00:00 +0000
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="FWD"

--FWD
Content-Type: text/plain; charset=utf-8

See the forwarded message.

--FWD
Content-Type: message/rfc822

From: carol@example.com
To: anna@example.org
Subject: {inner_subject}
Date: Fri, 25 Dec 2026 10:00:00 +0000
Message-ID: <inner-1@example.com>
MIME-Version: 1.0
Content-Type: text/plain; charset=utf-8

Inner body text.

--FWD
Content-Type: message/rfc822; name="saved.eml"
Content-Disposition: attachment; filename="saved.eml"

From: dave@example.com
Subject: second

Second inner.

--FWD--
""")

# 7. File names per RFC 2231: filename* in UTF-8 and continuations filename*0*/filename*1*, and also RFC 2047 in
#    name.
name_a = "Отчёт 2026.pdf"
name_b = "Договор поставки №7.docx"
enc_b = urllib.parse.quote(name_b.encode("utf-8"), safe="")
half = len(enc_b) // 2
# don't cut in the middle of %XX
while enc_b[half - 1] == "%" or (half >= 2 and enc_b[half - 2] == "%"):
    half += 1
write("rfc2231-filenames.eml", f"""From: anna@example.org
To: bob@example.com
Subject: Files
Date: Sun, 27 Dec 2026 11:00:00 +0000
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="F"

--F
Content-Type: text/plain

Files attached.

--F
Content-Type: application/pdf
Content-Disposition: attachment; filename*=UTF-8''{urllib.parse.quote(name_a.encode("utf-8"), safe="")}
Content-Transfer-Encoding: base64

{b64(PDF)}
--F
Content-Type: application/vnd.openxmlformats-officedocument.wordprocessingml.document
Content-Disposition: attachment;
 filename*0*=UTF-8''{enc_b[:half]};
 filename*1*={enc_b[half:]}
Content-Transfer-Encoding: base64

{b64(b"PK fake docx")}
--F
Content-Type: image/png; name="{ew_b("картинка.png", "utf-8")}"
Content-Disposition: attachment
Content-Transfer-Encoding: base64

{b64(PNG)}
--F--
""")

# 8. Odd headers: no Content-Type and From, a malformed date, an address group, an unreadable Message-ID.
write("odd-headers.eml", """To: Team: alice@example.com, Bob <bob@example.com>;, undisclosed-recipients:;
Subject: plain   subject
 folded onto two lines
Date: not a real date
X-Broken-Header-Without-Value:
Message-ID: garbage-without-brackets
References: <a@example.com>
 <b@example.com>

Body without any MIME headers.
Second line.
""")

# 9. format=flowed.
SP = " "
write("flowed.eml", f"""From: flow@example.com
To: anna@example.org
Subject: Flowed
Date: Mon, 28 Dec 2026 10:00:00 +0000
MIME-Version: 1.0
Content-Type: text/plain; charset=utf-8; format=flowed

This is a long line that was wrapped by the sender because it is flowed{SP}
text and should be joined.
> quoted line

New paragraph.
""")

# 10. HTML with dangerous content, a remote image and a cid image.
html10 = """<html><head><meta http-equiv="refresh" content="0;url=https://evil.example/"><base href="https://evil.example/"><link rel="stylesheet" href="https://evil.example/x.css"><style>@import url(https://evil.example/i.css); .x{background:url(https://tracker.example/bg.png)}</style></head>
<body bgcolor="#fafafa" onload="alert(1)"><script>alert(1)</script><p onclick="alert(2)">Hi <a href="javascript:alert(3)">bad</a> <a href="https://example.org/ok">ok</a></p>
<img src="https://tracker.example/pixel.gif" width="1" height="1"><img src="cid:pic@x"><iframe src="https://evil.example/"></iframe><form action="https://evil.example/"><input name="p"><button>Go</button></form></body></html>"""
write("hostile-html.eml", f"""From: spam@example.com
To: anna@example.org
Subject: Hostile
Date: Tue, 29 Dec 2026 10:00:00 +0000
MIME-Version: 1.0
Content-Type: multipart/related; boundary="R"

--R
Content-Type: text/html; charset=utf-8
Content-Transfer-Encoding: base64

{b64(html10.encode("utf-8"))}
--R
Content-Type: image/png
Content-ID: <pic@x>
Content-Transfer-Encoding: base64

{b64(PNG)}
--R--
""")
print("ok")
