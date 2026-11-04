"""Fixed, read-only Discuz observations for 清水河畔 original threads."""
import re
from urllib.parse import parse_qs, urlsplit

HOST = 'bbs.uestc.edu.cn'


def thread_id(url):
    parts = urlsplit(url)
    if parts.hostname != HOST:
        return None
    match = re.fullmatch(r'/thread-(\d+)-\d+-\d+\.html', parts.path)
    if match:
        return match[1]
    query = parse_qs(parts.query)
    tid = query.get('tid', [''])[0]
    if parts.path == '/forum.php' and query.get('mod') == ['viewthread'] and tid.isdecimal():
        return tid
    return None


def profile_id(url):
    parts = urlsplit(url)
    query = parse_qs(parts.query)
    uid = query.get('uid', [''])[0]
    if parts.hostname == HOST and parts.path == '/home.php' and query.get('mod') == ['space'] and uid.isdecimal():
        return uid
    return None


# Select only the first original post, excluding replies and forum chrome.
# No credentials, form fields, inline scripts, or browser storage are read.
READ_JS = r"""(() => {
 const post = document.querySelector('#postlist > div[id^="post_"]');
 const body = post?.querySelector('[id^="postmessage_"]');
 const copy = body?.cloneNode(true);
 copy?.querySelectorAll('script,style,form,iframe,button').forEach(e=>e.remove());
 copy?.querySelectorAll('img').forEach(e=>{const src=e.getAttribute('zoomfile')||e.getAttribute('file')||e.getAttribute('src'); if(src)e.setAttribute('src',new URL(src,location.href).href);});
 const date = post?.querySelector('.authi em');
 const stamp = date?.querySelector('span[title]')?.getAttribute('title') || (date?.innerText||'').replace('发表于','').trim();
 const author = post?.querySelector('.authi .xw1')?.innerText?.trim();
 const source = document.querySelector('#ct h2.xs2')?.innerText?.trim();
 const links = Array.from(document.querySelectorAll('.tl th > a[href]')).filter(a=>new URL(a.href).searchParams.get('mod')==='viewthread').map(a=>({url:a.href,text:a.innerText.trim(),activity:''})).slice(0,30);
 const text = body?.innerText || document.querySelector('#messagetext, .alert_info')?.innerText || links.map(a=>a.text).join('\n');
 const points = Array.from(text);
 return {document_href:document.URL,document_time_origin:performance.timeOrigin,document_ready_state:document.readyState,title:document.querySelector('#thread_subject')?.innerText||document.title,text:text.slice(0,2000),links,description:'',description_present:false,publication_text:stamp||'',dates:stamp?[stamp+'+08:00']:[],authors:author?[author]:[],source_authors:source?[source]:[],body:points.slice(__BODY_OFFSET__,__BODY_OFFSET__+6000).join(''),body_offset:__BODY_OFFSET__,body_end:Math.min(__BODY_OFFSET__+6000,points.length),body_total:points.length,body_truncated:__BODY_OFFSET__+6000<points.length,images:Array.from(copy?.querySelectorAll('img')||[]).map(e=>({url:e.src,alt:e.alt,width:null,height:null})),body_html:copy?.innerHTML||'',login_required:!document.querySelector('a[href*="action=logout"]')};
})()"""
