from lxml import html

from myrss.column_markdown import render_markdown
from myrss.display import sanitize_html
from myrss.html_lint import lint_html, repair_html
from myrss.translation_dom import prepare, render
from myrss.typography import normalize


def test_markdown_math_survives_repair_spacing_and_translation():
    formulas = [
        r"$$x_{a} _y_  *z*$$", r"\[a  <  b \text{中文AI,测试} & c\]",
        r"\(x_1 + _y_ \times *z*\)", r"$latex x_i^2 + _j_ $", r"$a_b *x* + _c_$",
        r"$2 + 2 = 4$", r"\(\text{https://example.org/a}\)",
    ]
    source = "Read **this** " + " then ".join(formulas) + " now."
    body = normalize(repair_html(sanitize_html(render_markdown(source)[0], "")))
    assert "<em>" not in body and "<strong>this</strong>" in body
    assert not lint_html(body)
    _, rows, _ = prepare(body)
    for row in rows:
        assert all(formula not in row["marked_source"] for formula in formulas)
        row["translated_marked"] = row["marked_source"].replace("Read", "阅读").replace("then", "然后")
    translated = normalize(repair_html(render(body, rows)))
    for value in (body, translated):
        text = html.fragment_fromstring(value).text_content()
        assert all(formula in text for formula in formulas)
        assert "<a " not in value
    assert "阅读" in translated and "然后" in translated


def test_multiline_and_long_math_only_is_never_translated():
    formula = "$$\n  f(x) = " + "a_i + " * 1200 + "\n- x\n\n  + y\n$$"
    body = repair_html(render_markdown(formula)[0])
    assert prepare(body)[1] == []
    assert html.fragment_fromstring(render(body, [])).text_content() == formula


def test_currency_code_tables_and_emphasis_around_math():
    body, _ = render_markdown(
        "Pay $100 **or** $200, $5.50 to $7.00. *Use $a*b*c$ here* and `$code$`\n\n"
        r"| $x|y$ | \(\|a\|\) |" "\n| --- | --- |"
    )
    assert "<strong>or</strong>" in body and "<em>Use $a*b*c$ here</em>" in body
    assert "<code>$code$</code>" in body
    assert r"<th>$x|y$</th><th>\(\|a\|\)</th>" in body
    _, rows, _ = prepare(body)
    prose = "".join(row["source_text"] for row in rows)
    assert all(price in prose for price in ("$100", "$200", "$5.50", "$7.00"))
    assert "$a*b*c$" not in prose and "$code$" not in prose


def test_translation_retains_spacing_between_formulas_and_prose():
    body = "<p>First $2x_i *a*b$ and  $y$ then $z$ 30 times.</p>"
    _, rows, _ = prepare(body)
    assert len(rows) == 1 and "$" not in rows[0]["marked_source"]
    rows[0]["translated_marked"] = rows[0]["marked_source"]
    assert render(body, rows) == body
