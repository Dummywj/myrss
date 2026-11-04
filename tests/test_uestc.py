from myrss.browser_content import content_identity, content_url, profile_identity
from myrss.browser_security import NavigationPolicy
from myrss.uestc import profile_id, thread_id

TARGET = 'https://bbs.uestc.edu.cn/home.php?mod=space&uid=299150&do=thread&view=me&order=dateline'


def test_discuz_thread_identity_includes_tid():
    first = 'https://bbs.uestc.edu.cn/forum.php?mod=viewthread&tid=2501427'
    other = 'https://bbs.uestc.edu.cn/forum.php?mod=viewthread&tid=2500758'
    assert content_identity(first) != content_identity(other)
    assert content_identity(first) == content_identity(first + '&page=2&from=space')
    assert content_identity(first) == content_identity('https://bbs.uestc.edu.cn/thread-2501427-1-1.html')
    assert content_url(first, TARGET)
    assert not content_url('https://bbs.uestc.edu.cn/forum.php?mod=post&tid=2501427', TARGET)
    assert not content_url('https://evil.example/forum.php?mod=viewthread&tid=2501427', TARGET)


def test_discuz_profile_and_navigation_scope():
    assert profile_identity(TARGET) == ('bbs.uestc.edu.cn', '299150')
    assert profile_id(TARGET.replace('299150', '297328')) == '297328'
    assert profile_id(TARGET.replace('299150', 'invalid')) is None
    assert thread_id(TARGET) is None
    assert NavigationPolicy(TARGET).check(TARGET, resolve=False) == TARGET
