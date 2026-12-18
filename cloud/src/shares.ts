import { randomToken } from "./crypto";

const lifetime = 7 * 86400_000;
export const maxShareBytes = 1_500_000;
export const meetingId = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function createShare(db: D1Database, user: string, id: string, ciphertext: string) {
  // AES-GCM combined box with a 12-byte nonce, encrypted JSON and a 16-byte tag.
  if (ciphertext.length < 40 || ciphertext.length > maxShareBytes || ciphertext.length % 4 !== 0 ||
      !/^[A-Za-z0-9+/]+={0,2}$/.test(ciphertext)) return null;
  const slug = randomToken();
  const expires = Date.now() + lifetime;
  // Rotate the URL atomically and cap active shares per account.
  const result = await db.prepare(`
    INSERT INTO meeting_shares (user_id, meeting_id, slug, ciphertext, expires_at)
    SELECT ?1, ?2, ?3, ?4, ?5 WHERE
      (SELECT COUNT(*) FROM meeting_shares WHERE user_id=?1 AND meeting_id<>?2 AND expires_at>?6) < 50
    ON CONFLICT(user_id, meeting_id) DO UPDATE SET
      slug=excluded.slug, ciphertext=excluded.ciphertext, expires_at=excluded.expires_at
  `).bind(user, id.toLowerCase(), slug, ciphertext, expires, Date.now()).run();
  return result.meta.changes ? { slug, expires } : null;
}

export async function serveShare(db: D1Database, slug: string): Promise<Response> {
  const headers = {
    "Cache-Control": "private, no-store", "Referrer-Policy": "no-referrer",
    "X-Robots-Tag": "noindex, nofollow, noarchive", "X-Content-Type-Options": "nosniff",
    "Cross-Origin-Resource-Policy": "same-origin", "X-Frame-Options": "DENY",
  };
  const row = /^[A-Za-z0-9_-]{43}$/.test(slug) && await db.prepare(
    "SELECT ciphertext, expires_at FROM meeting_shares WHERE slug=?1 AND expires_at>?2"
  ).bind(slug, Date.now()).first<{ciphertext: string; expires_at: number}>();
  if (!row) return new Response("This meeting link has expired or been revoked.", { status: 404, headers });
  const nonce = randomToken();
  return new Response(viewer(row.ciphertext, row.expires_at, nonce), { headers: {
    ...headers, "Content-Type": "text/html; charset=utf-8",
    "Content-Security-Policy": `default-src 'none'; style-src 'nonce-${nonce}'; script-src 'nonce-${nonce}'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`,
  }});
}

// The key is in the URL fragment. No remote resources, HTML from users, tracking or API requests.
function viewer(box: string, expires: number, nonce: string) {
  return `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Shared meeting · OpenScribe</title>
<style nonce="${nonce}">
:root{color-scheme:light dark;--bg:light-dark(#fcfbf8,#171816);--ink:light-dark(#222421,#f2f1eb);--sub:light-dark(#62645c,#b5b6ac);--accent:light-dark(#924b10,#f3bd72);--line:light-dark(#e0ded6,#393a37)}
*{box-sizing:border-box}body{margin:auto;background:var(--bg);color:var(--ink);font:16px/1.65 system-ui,sans-serif;max-width:810px;padding:0 clamp(20px,5vw,42px) 60px;overflow-wrap:anywhere}
header,footer{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:23px 0;font-size:13px;color:var(--sub);border-bottom:1px solid var(--line)}
strong{color:var(--ink);font-size:16px}strong:before{content:"";display:inline-block;vertical-align:middle;margin-right:9px;background:var(--accent);width:8px;height:17px;border-radius:8px}
h1{font-size:clamp(27px,5vw,39px);letter-spacing:-.04em;line-height:1.15;margin:42px 0 10px}
h2,summary{font-size:19px;font-weight:650}h3{font-size:16px;margin:26px 0 6px}p{margin:0 0 12px;white-space:pre-wrap}small{color:var(--sub)}
section,details{padding:20px 0;border-top:1px solid var(--line);margin-top:24px}section+section,section+details{margin-top:0}
summary{cursor:pointer}summary::marker{color:var(--accent)}button{color:var(--ink);font:inherit;border:1px solid var(--line);background:none;padding:6px 14px;border-radius:9px;cursor:pointer}
li{margin-bottom:6px}li::marker{color:var(--accent)}ul{padding-left:22px;margin:4px 0 18px}
details p{margin:18px 0 0;line-height:1.55}footer{border-top:1px solid var(--line);border-bottom:none}
@media print{header button{display:none}body{color:#111;background:white}}
</style>
<header><strong>OpenScribe</strong><button hidden id="print">Print or save PDF</button></header>
<main id="meeting">Opening the shared meeting…</main><footer id="expiry"></footer>
<script nonce="${nonce}">
const main=document.getElementById("meeting");
function add(parent,tag,value){const el=document.createElement(tag);el.textContent=value;parent.append(el);return el}
function documentText(parent,text){
 let list;
 for(const line of text.split("\\n")){
  if(line.startsWith("- ")||line.startsWith("* ")){
   list=list||add(parent,"ul","");add(list,"li",line.slice(2));continue
  }
  list=null;
  if(line.trim())add(parent,/^#{1,4} /.test(line)?"h3":"p",line.replace(/^#{1,4} /,""))
 }
}
(async()=>{
 const encoded=location.hash.slice(1);
 if(!/^[A-Za-z0-9_-]{43}$/.test(encoded))throw Error();
 const bytes=s=>Uint8Array.from(atob(s),c=>c.charCodeAt(0));
 const key=await crypto.subtle.importKey("raw",bytes(encoded.replaceAll("-","+").replaceAll("_","/")+"="),"AES-GCM",false,["decrypt"]);
 const data=bytes("${box}");
 const plain=await crypto.subtle.decrypt({name:"AES-GCM",iv:data.slice(0,12)},key,data.slice(12));
 const obj=JSON.parse(new TextDecoder().decode(plain));
 main.replaceChildren();
 add(main,"h1",obj.title);add(main,"small",obj.date+"  ·  "+obj.duration);
 for(const [heading,text] of [["Summary",obj.summary],["Notes",obj.notes]]){
  if(!text)continue;
  const section=add(main,"section","");add(section,"h2",heading);documentText(section,text)
 }
 if(obj.transcript){
  const details=add(main,"details","");add(details,"summary","Transcript");details.open=!obj.summary;
  for(const passage of obj.transcript.split("\\n\\n")){const [who,...rest]=passage.split("\\n");add(details,"small",who);add(details,"p",rest.join("\\n"))}
 }
 document.getElementById("expiry").textContent="Shared snapshot · Link expires "+new Date(${expires}).toLocaleString();
 const printButton=document.getElementById("print");printButton.hidden=false;
 printButton.onclick=()=>{const d=main.querySelector("details");if(d)d.open=true;window.print()};
})().catch(()=>{main.textContent="Couldn’t open this meeting. Ask the sender for the complete link, including the part after #."})
</script></html>`;
}
