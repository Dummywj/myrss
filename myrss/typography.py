"""Rule-based article typography normalization. Deterministic; no AI involved."""

from lxml import html

from myrss.translation_dom import serialize
from myrss.zh_spacing import space_zh_html

KEEP_ATTRIBUTES = {"a": {"href", "title"}, "img": {"src", "alt", "title"}}
UNWRAP = {"font", "center", "u"}
# Elements that carry no content when they hold no text and no media.
PRUNABLE = {
    "p", "div", "span", "section", "strong", "em", "b", "i", "blockquote", "li", "ul", "ol",
    "h1", "h2", "h3", "h4", "h5", "h6", "figure", "figcaption", "aside", "a", "details",
}
MEDIA = {"img", "video", "audio", "iframe", "hr", "table", "pre", "svg", "picture"}
SPACE = " ​　 \t\r\n"


def blank(value):
    return not (value or "").strip(SPACE)


def is_empty(element):
    if element.tag not in PRUNABLE:
        return False
    if blank("".join(element.itertext())) is False:
        return False
    return not any(child.tag in MEDIA for child in element.iterdescendants())


def strip_attributes(root):
    for element in root.iter():
        if not isinstance(element.tag, str):
            continue
        allowed = KEEP_ATTRIBUTES.get(element.tag, set())
        for name in list(element.attrib):
            if name not in allowed:
                del element.attrib[name]


def unwrap(root):
    for element in list(root.iter(*UNWRAP)):
        element.drop_tag()


def collapse_breaks(root):
    for br in list(root.iter("br")):
        previous = br.getprevious()
        if previous is not None and previous.tag == "br" and blank(previous.tail):
            previous.tail = (previous.tail or "") + (br.tail or "")
            br.getparent().remove(br)
    for br in list(root.iter("br")):
        parent = br.getparent()
        if parent is None:
            continue
        first = parent.index(br) == 0 and blank(parent.text)
        last = br.getnext() is None and blank(br.tail)
        if (first or last) and parent is not root:
            tail = br.tail or ""
            previous = br.getprevious()
            if previous is not None:
                previous.tail = (previous.tail or "") + tail
            else:
                parent.text = (parent.text or "") + tail
            parent.remove(br)


def prune_empty(root):
    changed = True
    while changed:
        changed = False
        for element in list(root.iterdescendants()):
            if isinstance(element.tag, str) and is_empty(element):
                tail = element.tail or ""
                parent = element.getparent()
                previous = element.getprevious()
                if previous is not None:
                    previous.tail = (previous.tail or "") + tail
                else:
                    parent.text = (parent.text or "") + tail
                parent.remove(element)
                changed = True


def trim_trailing(root):
    while len(root):
        last = root[-1]
        if blank(last.tail) and (last.tag == "br" or is_empty(last)):
            root.remove(last)
            continue
        break


def normalize_structure(value):
    """Structure cleanup only; visible text is untouched so translation fingerprints stay valid."""
    if not value or blank(value):
        return value
    root = html.fragment_fromstring(value, create_parent="div")
    strip_attributes(root)
    unwrap(root)
    collapse_breaks(root)
    prune_empty(root)
    trim_trailing(root)
    return serialize(root).strip()


def normalize(value):
    """Full typography pass: structure cleanup, then CJK/Latin spacing."""
    return space_zh_html(normalize_structure(value))
