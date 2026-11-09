import pytest

from myrss.ai_summary import validate_summary


def test_summary_typography():
    assert validate_summary({"summary_html": "<p>这是一篇介绍AI的简短文章,有两个要点。</p>"}, "x" * 200)


@pytest.mark.parametrize("value", [
    {"summary_html": "<script>这是一篇恶意文章</script>"},
    {"summary_html": '<p onclick="bad()">这是一篇恶意文章。</p>'},
    {"summary_html": "<p>抱歉，我无法提供总结。</p>"},
    {"summary_html": "<p>English without Chinese.</p>"},
    {"summary_html": "<p>短</p>"},
    {"other": "无效"},
])
def test_summary_rejects(value):
    with pytest.raises(ValueError):
        validate_summary(value, "x" * 500)
