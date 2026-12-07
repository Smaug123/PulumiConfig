"""Property tests for reading PureGym's API and describing what to send it."""

import contextlib
import email.message
import http.client
import http.server
import io
import json
import re
import threading
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

import pytest
from hypothesis import given, strategies as st

from puregym import (
    USER_AGENT,
    PureGym,
    Token,
    answer,
    api_request,
    label,
    parse_attendance,
    parse_gyms,
    parse_token,
    prometheus_text,
    respond,
    serve,
    token_is_fresh,
    token_request,
)

# PureGym's own fields are ints, so a bool, which Python counts as an int, isn't one.
not_ints = st.one_of(st.booleans(), st.floats(), st.text(), st.none(), st.lists(st.integers()))
extra_fields = st.dictionaries(st.text().filter(lambda k: k not in ("Id", "Name", "TotalPeopleInGym")), st.integers())


@given(st.dictionaries(st.integers(), st.text()), st.lists(extra_fields))
def test_parse_gyms_reads_each_gym_s_id_and_name(gyms: dict[int, str], extras: list[dict[str, int]]) -> None:
    body = [
        {**extras[i % len(extras)], "Id": gym_id, "Name": name} if extras else {"Id": gym_id, "Name": name}
        for i, (gym_id, name) in enumerate(gyms.items())
    ]
    assert parse_gyms(json.dumps(body).encode()) == gyms


@given(not_ints)
def test_parse_gyms_rejects_an_id_which_isn_t_an_int(gym_id: Any) -> None:
    with pytest.raises(ValueError):
        parse_gyms(json.dumps([{"Id": gym_id, "Name": "Somewhere"}]).encode())


@given(st.one_of(st.dictionaries(st.text(), st.integers()), st.integers(), st.text()))
def test_parse_gyms_rejects_anything_but_a_list_of_gyms(body: Any) -> None:
    with pytest.raises(ValueError):
        parse_gyms(json.dumps(body).encode())


def test_parse_gyms_rejects_a_gym_without_a_name() -> None:
    with pytest.raises(ValueError):
        parse_gyms(json.dumps([{"Id": 19}]).encode())


def test_parse_gyms_rejects_a_repeated_id() -> None:
    with pytest.raises(ValueError):
        parse_gyms(json.dumps([{"Id": 19, "Name": "A"}, {"Id": 19, "Name": "B"}]).encode())


@given(st.integers(min_value=0), extra_fields)
def test_parse_attendance_reads_the_people_in_the_gym(people: int, extra: dict[str, int]) -> None:
    assert parse_attendance(json.dumps({**extra, "TotalPeopleInGym": people}).encode()) == people


@given(st.one_of(not_ints, st.integers(max_value=-1)))
def test_parse_attendance_rejects_anything_but_a_count(people: Any) -> None:
    with pytest.raises(ValueError):
        parse_attendance(json.dumps({"TotalPeopleInGym": people}).encode())


@given(st.one_of(st.lists(st.integers()), st.integers(), st.dictionaries(st.text().filter(lambda k: k != "TotalPeopleInGym"), st.integers())))
def test_parse_attendance_rejects_an_answer_without_a_count(body: Any) -> None:
    with pytest.raises(ValueError):
        parse_attendance(json.dumps(body).encode())


def test_parse_rejects_what_isn_t_json() -> None:
    for parse in (parse_gyms, parse_attendance):
        with pytest.raises(ValueError):
            parse(b"<html>Service Unavailable</html>")


# What can go in a header: printable ASCII, without spaces.
header_safe = st.text(st.characters(min_codepoint=0x21, max_codepoint=0x7E), min_size=1)


@given(header_safe, st.integers(min_value=1), st.floats(min_value=0, max_value=1e12))
def test_parse_token_expires_when_the_answer_says(value: str, expires_in: int, now: float) -> None:
    token = parse_token(json.dumps({"access_token": value, "expires_in": expires_in, "token_type": "Bearer"}).encode(), now)
    assert token == Token(value=value, expires_at=now + expires_in)


@given(
    st.one_of(
        st.fixed_dictionaries({"access_token": st.just(""), "expires_in": st.integers(min_value=1)}),
        st.fixed_dictionaries({"access_token": header_safe, "expires_in": st.one_of(not_ints, st.integers(max_value=0))}),
        st.fixed_dictionaries({"access_token": not_ints.filter(lambda v: not isinstance(v, str)), "expires_in": st.integers(min_value=1)}),
        st.fixed_dictionaries({"expires_in": st.integers(min_value=1)}),
    )
)
def test_parse_token_rejects_an_answer_without_a_usable_token(body: dict[str, Any]) -> None:
    with pytest.raises(ValueError):
        parse_token(json.dumps(body).encode(), 0.0)


@given(st.floats(min_value=0, max_value=1e12), st.floats(min_value=0, max_value=1e12))
def test_a_token_is_renewed_a_minute_before_it_expires(expires_at: float, now: float) -> None:
    assert token_is_fresh(Token(value="t", expires_at=expires_at), now) == (now < expires_at - 60)


@given(st.floats(min_value=0, max_value=1e12))
def test_there_being_no_token_means_getting_one(now: float) -> None:
    assert not token_is_fresh(None, now)


@given(st.text(), st.text())
def test_token_request_signs_in_with_the_email_and_pin(email: str, pin: str) -> None:
    request = token_request("https://auth.example/connect/token", email, pin)
    assert request.full_url == "https://auth.example/connect/token"
    assert request.get_method() == "POST"
    assert isinstance(request.data, bytes)
    form = urllib.parse.parse_qs(request.data.decode(), keep_blank_values=True, strict_parsing=True)
    assert form == {
        "grant_type": ["password"],
        "username": [email],
        "password": [pin],
        "scope": ["pgcapi"],
        "client_id": ["ro.client"],
    }
    assert request.get_header("User-agent") == USER_AGENT


@given(st.text(min_size=1).filter(lambda t: "\n" not in t and "\r" not in t))
def test_api_request_carries_the_token(value: str) -> None:
    request = api_request("https://api.example/api", "/v2/gyms/", Token(value=value, expires_at=0.0))
    assert request.full_url == "https://api.example/api/v2/gyms/"
    assert request.get_method() == "GET"
    assert request.get_header("Authorization") == f"Bearer {value}"
    assert request.get_header("User-agent") == USER_AGENT


@given(st.text())
def test_label_keeps_only_letters_digits_and_spaces(name: str) -> None:
    assert all(c == " " or c.isalnum() for c in label(name))
    assert label(label(name)) == label(name)


def test_label_keeps_a_plain_name() -> None:
    assert label("London Oval") == "London Oval"


@given(st.lists(st.tuples(st.text(), st.integers(min_value=0))))
def test_prometheus_text_gives_one_sample_per_gym(fullness: list[tuple[str, int]]) -> None:
    lines = prometheus_text(fullness).splitlines()
    samples = []
    for line in lines:
        match = re.fullmatch(r'fullness\{label="([^"\\\n]*)"\} (\d+)', line)
        assert match is not None, line
        samples.append((match.group(1), int(match.group(2))))
    assert samples == [(label(name), people) for name, people in fullness]


class Recorded(PureGym):
    """PureGym with canned answers in place of the network, recording what it's asked."""

    def __init__(self, clock: "Clock", gyms: dict[int, str], people: dict[int, int], expires_in: int = 3600) -> None:
        super().__init__("https://auth.example/connect/token", "https://api.example/api", "member@example.com", "12345678", clock)
        self.gym_list, self.people, self.expires_in = gyms, people, expires_in
        self.requests: list[str] = []
        # How many API requests from now to refuse as unauthorised.
        self.refusals = 0
        self.tokens_issued = 0

    def _send(self, request: urllib.request.Request) -> bytes:
        self.requests.append(request.full_url)
        if request.full_url.startswith("https://auth.example/"):
            self.tokens_issued += 1
            return json.dumps({"access_token": f"token{self.tokens_issued}", "expires_in": self.expires_in}).encode()
        assert request.get_header("Authorization") == f"Bearer token{self.tokens_issued}"
        if self.refusals:
            self.refusals -= 1
            raise urllib.error.HTTPError(request.full_url, 401, "Unauthorized", email.message.Message(), None)
        if request.full_url == "https://api.example/api/v2/gyms/":
            return json.dumps([{"Id": i, "Name": n, "Location": {}} for i, n in self.gym_list.items()]).encode()
        gym_id = int(request.full_url.removeprefix("https://api.example/api/v2/gymSessions/gym?gymId="))
        return json.dumps({"TotalPeopleInGym": self.people[gym_id], "TotalPeopleInClasses": 0}).encode()


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


@pytest.fixture
def clock() -> Clock:
    return Clock()


def test_signs_in_once_and_keeps_the_token_until_it_nearly_expires(clock: Clock) -> None:
    api = Recorded(clock, {19: "London Oval"}, {19: 5}, expires_in=600)
    api.attendance(19)
    clock.now += 31
    api.attendance(19)
    assert api.tokens_issued == 1
    clock.now += 600 - 60
    api.attendance(19)
    assert api.tokens_issued == 2


def test_signs_in_again_once_when_the_token_is_refused(clock: Clock) -> None:
    api = Recorded(clock, {19: "London Oval"}, {19: 5})
    api.refusals = 1
    assert api.attendance(19) == 5
    assert api.tokens_issued == 2
    clock.now += 31
    api.refusals = 2
    with pytest.raises(urllib.error.HTTPError):
        api.attendance(19)
    assert api.tokens_issued == 3


@given(st.lists(st.floats(min_value=0, max_value=100), max_size=20))
def test_asks_for_a_gym_s_attendance_at_most_every_30_seconds(gaps: list[float]) -> None:
    clock = Clock()
    api = Recorded(clock, {19: "London Oval"}, {19: 5})
    asked_at: list[float] = []
    for gap in [0.0, *gaps]:
        clock.now += gap
        before = len(api.requests)
        api.attendance(19)
        if any("gymSessions" in r for r in api.requests[before:]):
            asked_at.append(clock.now)
    assert all(later - earlier > 30 for earlier, later in zip(asked_at, asked_at[1:]))
    assert asked_at[0] == 1000.0


def test_fullness_prometheus_gives_each_asked_for_gym(clock: Clock) -> None:
    api = Recorded(clock, {19: "London Oval", 7: "Leeds"}, {19: 5, 7: 0})
    assert respond(api, "/fullness-prometheus", {"gym_id": ["19", "7"]}) == (
        200,
        'fullness{label="London Oval"} 5\nfullness{label="Leeds"} 0\n',
    )
    assert respond(api, "/fullness-prometheus", {"gym_id": ["8"]})[0] == 404
    assert respond(api, "/fullness-prometheus", {"gym_id": ["x"]})[0] == 400
    assert respond(api, "/fullness-prometheus", {})[0] == 400


def test_fullness_finds_a_gym_by_id_or_name(clock: Clock) -> None:
    api = Recorded(clock, {19: "London Oval", 7: "Leeds"}, {19: 5, 7: 2})
    assert respond(api, "/fullness", {}) == (200, "5 people are in London Oval\n")
    assert respond(api, "/fullness", {"gym_id": ["7"]}) == (200, "2 people are in Leeds\n")
    assert respond(api, "/fullness", {"gym_name": ["leeds"]}) == (200, "2 people are in Leeds\n")
    assert respond(api, "/fullness", {"gym_name": ["Nowhere"]})[0] == 404
    assert respond(api, "/fullness", {"gym_id": ["7"], "gym_name": ["Leeds"]})[0] == 400
    assert respond(api, "/gym-mapping", {}) == (200, "19: London Oval\n7: Leeds\n")
    assert respond(api, "/elsewhere", {})[0] == 404


class Failing(Recorded):
    """Recorded, but every request fails as this says until it's told to stop."""

    def __init__(self, clock: Clock, failure: Exception) -> None:
        super().__init__(clock, {19: "London Oval"}, {19: 5})
        self.failure: Exception | None = failure

    def _send(self, request: urllib.request.Request) -> bytes:
        if self.failure is not None:
            self.requests.append(request.full_url)
            raise self.failure
        return super()._send(request)


@pytest.mark.parametrize(
    "failure",
    [
        urllib.error.HTTPError("https://api.example/", 429, "Too Many Requests", email.message.Message(), None),
        urllib.error.URLError("unreachable"),
        http.client.IncompleteRead(b"{", 10),
        ValueError("not JSON"),
    ],
)
def test_waits_a_minute_after_a_failure_before_asking_again(clock: Clock, failure: Exception) -> None:
    api = Failing(clock, failure)
    assert answer(api, "/fullness-prometheus", {"gym_id": ["19"]})[0] == 502
    asked = len(api.requests)
    clock.now += 59
    assert answer(api, "/fullness-prometheus", {"gym_id": ["19"]})[0] == 503
    assert len(api.requests) == asked
    api.failure = None
    clock.now += 2
    assert answer(api, "/fullness-prometheus", {"gym_id": ["19"]}) == (200, 'fullness{label="London Oval"} 5\n')


@pytest.mark.parametrize("bad", ["²", "x", "", "19.0"])
def test_a_gym_id_which_isn_t_a_number_is_a_bad_request_without_asking_puregym(clock: Clock, bad: str) -> None:
    api = Recorded(clock, {19: "London Oval"}, {19: 5})
    assert answer(api, "/fullness-prometheus", {"gym_id": [bad]})[0] == 400
    assert answer(api, "/fullness", {"gym_id": [bad]})[0] == 400
    assert api.requests == []


def test_a_gym_id_parses_as_python_reads_numbers(clock: Clock) -> None:
    api = Recorded(clock, {19: "London Oval"}, {19: 5})
    assert answer(api, "/fullness", {"gym_id": ["+19"]}) == (200, "5 people are in London Oval\n")


def test_a_misspelt_gym_name_finds_the_closest_gym_and_says_so(clock: Clock) -> None:
    api = Recorded(clock, {19: "London Oval", 7: "Leeds"}, {19: 5, 7: 2})
    status, text = answer(api, "/fullness", {"gym_name": ["London Ovl"]})
    assert status == 200
    assert text == "No gym is called London Ovl, so this is the closest: London Oval\n5 people are in London Oval\n"
    assert answer(api, "/fullness", {"gym_name": ["Zzzzzz"]})[0] == 404


class Recording(http.server.BaseHTTPRequestHandler):
    """Answers a sign-in with a token, and redirects every other request to `elsewhere`."""

    elsewhere = ""
    seen: list[tuple[str, str | None]] = []

    def do_POST(self) -> None:
        self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps({"access_token": "secret-token", "expires_in": 3600}).encode())

    def do_GET(self) -> None:
        type(self).seen.append((self.path, self.headers.get("Authorization")))
        if type(self).elsewhere:
            self.send_response(302)
            self.send_header("Location", type(self).elsewhere + self.path)
            self.end_headers()
        else:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps({"TotalPeopleInGym": 1}).encode())

    def log_message(self, format: str, *args: Any) -> None:
        pass


def test_the_token_never_follows_a_redirect() -> None:
    class Origin(Recording):
        seen: list[tuple[str, str | None]] = []

    class Elsewhere(Recording):
        seen: list[tuple[str, str | None]] = []

    servers = [http.server.HTTPServer(("127.0.0.1", 0), handler) for handler in (Origin, Elsewhere)]
    for server in servers:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    origin, elsewhere = (f"http://127.0.0.1:{server.server_address[1]}" for server in servers)
    Origin.elsewhere = elsewhere
    try:
        api = PureGym(f"{origin}/connect/token", f"{origin}/api", "member@example.com", "12345678")
        try:
            api.attendance(19)
            refused = None
        except urllib.error.HTTPError as e:
            refused = e.code
        assert Elsewhere.seen == [], "the token reached another server"
        assert Origin.seen == [("/api/v2/gymSessions/gym?gymId=19", "Bearer secret-token")]
        assert refused == 302
    finally:
        for server in servers:
            server.shutdown()


class Slow(Failing):
    """Failing, but each request takes this long on the clock, whether or not it fails."""

    def __init__(self, clock: Clock, failure: Exception | None, seconds: float) -> None:
        super().__init__(clock, failure or ValueError("unused"))
        self.failure, self.clock, self.seconds = failure, clock, seconds

    def _send(self, request: urllib.request.Request) -> bytes:
        self.clock.now += self.seconds
        return super()._send(request)


def test_the_minute_after_a_failure_counts_from_when_it_failed(clock: Clock) -> None:
    api = Slow(clock, urllib.error.URLError("timed out"), 30)
    assert answer(api, "/fullness-prometheus", {"gym_id": ["19"]})[0] == 502
    asked = len(api.requests)
    clock.now += 59
    assert answer(api, "/fullness-prometheus", {"gym_id": ["19"]})[0] == 503
    assert len(api.requests) == asked


def test_a_slow_sign_in_doesn_t_shorten_the_wait_between_attendance_requests(clock: Clock) -> None:
    api = Slow(clock, None, 20)
    api.attendance(19)
    asked_at = clock.now
    clock.now = asked_at + 11
    api.attendance(19)
    assert sum("gymSessions" in r for r in api.requests) == 1


@given(st.sampled_from(["Bearer token1", "12345678", "member@example.com"]), st.text(), st.text())
def test_an_error_answer_never_repeats_a_credential(credential: str, before: str, after: str) -> None:
    clock = Clock()
    api = Slow(clock, None, 0)
    # Signed in, so that the token which a failure might quote is one which the client holds.
    assert answer(api, "/fullness", {})[0] == 200
    api.failure = ValueError(before + credential + after)
    clock.now += 31
    logged = io.StringIO()
    with contextlib.redirect_stderr(logged):
        status, text = answer(api, "/fullness", {})
    assert status == 502
    for secret in ("token1", "12345678", "member@example.com"):
        assert secret not in text
        assert secret not in logged.getvalue()


@given(st.text(min_size=1).filter(lambda t: any(not c.isprintable() or c.isspace() or not c.isascii() for c in t)))
def test_parse_token_rejects_a_token_which_couldn_t_go_in_a_header(value: str) -> None:
    with pytest.raises(ValueError):
        parse_token(json.dumps({"access_token": value, "expires_in": 3600}).encode(), 0.0)


@pytest.mark.parametrize("path", ["/fullness?gym_id=", "/fullness-prometheus?gym_id=", "/fullness-prometheus?gym_id=19&gym_id="])
def test_an_empty_gym_id_in_a_request_is_a_bad_request(clock: Clock, path: str) -> None:
    api = Recorded(clock, {19: "London Oval"}, {19: 5})
    assert serve(api, path)[0] == 400
    assert api.requests == []


def test_serve_answers_requests_as_they_arrive(clock: Clock) -> None:
    api = Recorded(clock, {19: "London Oval", 7: "Leeds"}, {19: 5, 7: 2})
    assert serve(api, "/fullness") == (200, "5 people are in London Oval\n")
    assert serve(api, "/fullness?gym_name=London%20Oval") == (200, "5 people are in London Oval\n")
    assert serve(api, "/fullness-prometheus?gym_id=19&gym_id=7") == (
        200,
        'fullness{label="London Oval"} 5\nfullness{label="Leeds"} 2\n',
    )
