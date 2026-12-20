"""Conservative Vietnamese instant-command phrases."""

import unicodedata

import pytest

from freefall import instant


@pytest.mark.parametrize(
    "text, dy",
    [
        ("cuộn xuống", 3 * instant.NOTCH_PX),
        (unicodedata.normalize("NFD", "cuộn xuống nhiều hơn"), 8 * instant.NOTCH_PX),
        ("cuộn lên", -3 * instant.NOTCH_PX),
        ("cuộn xuống 2 lần", 2 * instant.NOTCH_PX),
        ("cuộn lên một chút", -instant.NOTCH_PX),
    ],
)
def test_vietnamese_scroll(text, dy):
    got = instant.match(text)
    assert got is not None and got.kind == "scroll" and got.dy == dy


@pytest.mark.parametrize(
    "text, keys",
    [
        (unicodedata.normalize("NFD", "tab tiếp   theo"), ("control", "tab")),
        ("tab tiếp theo", ("control", "tab")),
        ("chuyển sang tab trước", ("control", "shift", "tab")),
        ("đổi tab tiếp theo", ("control", "tab")),
    ],
)
def test_vietnamese_tab_switching(text, keys):
    got = instant.match(text)
    assert got is not None and got.kind == "press" and got.keys == keys


@pytest.mark.parametrize("text", ["tìm", "tìm trên trang này", "mở thanh tìm kiếm"])
def test_vietnamese_find_is_browser_only(text):
    assert instant.match(text, platform="macos", app="Safari").keys == ("cmd", "f")
    assert instant.match(text, app="Notes") is None


@pytest.mark.parametrize("text", ["quay lại", "quay lại trang trước", "trở về"])
def test_vietnamese_back_is_browser_only(text):
    assert instant.match(text, platform="windows", app="Chrome").keys == ("alt", "left")
    assert instant.match(text, platform="windows", app="Mail") is None


def test_decomposed_vietnamese_accents_match():
    text = unicodedata.normalize("NFD", "quay lại")
    assert instant.match(text, platform="macos", app="Safari").keys == ("cmd", "[")


@pytest.mark.parametrize(
    "text",
    [
        "cuộn xuống 0",
        "cuộn lên 31",
        "cuộn xuống rồi mở tab",
        "tìm người giúp tôi",
        "quay lại và đóng tab",
        "chuyển sang tab của công việc",
    ],
)
def test_longer_vietnamese_requests_remain_model_bound(text):
    assert instant.match(text, platform="macos", app="Safari") is None


@pytest.mark.parametrize(
    "phrase,key",
    [
        ("Mở một tab mới.", "t"),
        ("Mở tab mới", "t"),
        ("Tải lại trang này", "r"),
        ("Làm mới trang hiện tại", "r"),
        ("Đi tới trang sau", "]"),
    ],
)
def test_short_browser_commands_require_a_known_browser(phrase, key):
    assert instant.match(phrase, platform="macos", app="Safari").keys == ("cmd", key)
    for app in (None, "Mail", "Notes"):
        assert instant.match(phrase, platform="macos", app=app) is None
    assert instant.match(phrase + " rồi mở kết quả", platform="macos", app="Safari") is None


def test_video_search_takes_only_an_explicit_first_step():
    text = "Mở YouTube, tìm nhạc Lofi và phát video thứ hai."
    prefix = instant.video_search_prefix(unicodedata.normalize("NFD", text), "Finder")
    assert prefix == 'open "https://www.youtube.com/results?search_query=nh%E1%BA%A1c+Lofi"'
    for app in ("Google Chrome", "Safari", None):
        assert instant.video_search_prefix(text, app) is None
    for ambiguous in (
        text + " Rồi đóng trang.", text.replace("nhạc", "nếu thấy nhạc"),
        text.replace("Lofi", "Lofi trên Safari"), text.replace("nhạc Lofi", "https://example.com"),
        text.replace("nhạc Lofi", "nhạc\nLofi"), text.replace("và phát", "và không phát"),
    ):
        assert instant.video_search_prefix(ambiguous, "Finder") is None
