"""Serves how many people are in PureGym's gyms, for Prometheus to scrape.

It signs in to PureGym's API as one member, with the email address and PIN in the files which
PUREGYM_EMAIL_FILE and PUREGYM_PIN_FILE name, and keeps the token until a minute before it expires.
However often it's asked, it asks PureGym for each gym's attendance at most every 30 seconds and
for the list of gyms at most once a day, and it serves one request at a time.

PureGym publishes no API. These are the version 2 endpoints which its app uses, as other members'
clients do; PureGym turned off version 1 in 2025.
"""

import difflib
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, HTTPServer
from typing import IO, Any, Callable, TypeVar

# Says what this is, rather than passing itself off as PureGym's app.
USER_AGENT = "puregym-attendance-chart/1.0 (one member's own chart of their gym's attendance)"
ATTENDANCE_CACHE_SECONDS = 30
GYMS_CACHE_SECONDS = 24 * 60 * 60
# After any failure, how long to wait before asking PureGym anything again.
RETRY_AFTER_SECONDS = 60
# London Oval
DEFAULT_GYM = 19


@dataclass(frozen=True)
class Token:
    value: str
    # In the units of time.monotonic.
    expires_at: float


def _count(value: Any) -> int | None:
    # JSON's numbers come back as bools too, which Python counts as ints.
    return value if isinstance(value, int) and not isinstance(value, bool) else None


def parse_token(body: bytes, now: float) -> Token:
    data = json.loads(body)
    if not isinstance(data, dict):
        raise ValueError("PureGym's token answer isn't an object")
    value, expires_in = data.get("access_token"), _count(data.get("expires_in"))
    if not isinstance(value, str) or not value:
        raise ValueError("PureGym's token answer has no access token")
    # It goes in a header, where a newline would end it early.
    if not all(c.isascii() and c.isprintable() and not c.isspace() for c in value):
        raise ValueError("PureGym's access token has characters which can't go in a header")
    if expires_in is None or expires_in <= 0:
        raise ValueError(f"PureGym's token answer has no lifetime: {data.get('expires_in')!r}")
    return Token(value=value, expires_at=now + expires_in)


def token_is_fresh(token: Token | None, now: float) -> bool:
    # Renewed a minute early, so that it can't expire between the check and its use.
    return token is not None and now < token.expires_at - 60


def parse_gyms(body: bytes) -> dict[int, str]:
    data = json.loads(body)
    if not isinstance(data, list):
        raise ValueError("PureGym's list of gyms isn't a list")
    gyms: dict[int, str] = {}
    for gym in data:
        gym_id, name = (_count(gym.get("Id")), gym.get("Name")) if isinstance(gym, dict) else (None, None)
        if gym_id is None or not isinstance(name, str):
            raise ValueError(f"PureGym's list of gyms has an entry without an ID and name: {gym!r}")
        if gym_id in gyms:
            raise ValueError(f"PureGym's list of gyms has gym {gym_id} twice")
        gyms[gym_id] = name
    return gyms


def parse_attendance(body: bytes) -> int:
    data = json.loads(body)
    people = _count(data.get("TotalPeopleInGym")) if isinstance(data, dict) else None
    if people is None or people < 0:
        raise ValueError(f"PureGym's attendance answer has no count of people: {data!r}")
    return people


def label(name: str) -> str:
    # As the earlier client did, so that the chart's series keep their names. It also leaves
    # nothing which Prometheus's text format would need escaped.
    return "".join(c for c in name if c == " " or c.isalnum())


def prometheus_text(fullness: list[tuple[str, int]]) -> str:
    return "".join(f'fullness{{label="{label(name)}"}} {people}\n' for name, people in fullness)


def token_request(auth_url: str, email: str, pin: str) -> urllib.request.Request:
    # The password grant for the client which PureGym's app identifies itself as. There's no other
    # way for a member to get a token for the API.
    form = {"grant_type": "password", "username": email, "password": pin, "scope": "pgcapi", "client_id": "ro.client"}
    return urllib.request.Request(
        auth_url,
        data=urllib.parse.urlencode(form).encode(),
        method="POST",
        headers={"User-Agent": USER_AGENT, "Content-Type": "application/x-www-form-urlencoded"},
    )


def api_request(api_url: str, path: str, token: Token) -> urllib.request.Request:
    return urllib.request.Request(
        api_url + path,
        method="GET",
        headers={"User-Agent": USER_AGENT, "Authorization": f"Bearer {token.value}", "Accept": "application/json"},
    )


# How asking PureGym can fail: an HTTP error status, a timeout or an unreachable server are OSErrors,
# a response cut short is an HTTPException, and an answer which isn't what this expects is a
# ValueError.
UPSTREAM_ERRORS = (OSError, http.client.HTTPException, ValueError)


class Waiting(Exception):
    """PureGym failed recently, so it isn't being asked again yet."""


class _NoRedirects(urllib.request.HTTPRedirectHandler):
    # urllib would send the token on to wherever a redirect points, so a redirect is an error.
    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: IO[bytes],
        code: int,
        msg: str,
        headers: http.client.HTTPMessage,
        newurl: str,
    ) -> None:
        return None


_OPENER = urllib.request.build_opener(_NoRedirects)

T = TypeVar("T")


class PureGym:
    """PureGym's API as one member sees it, asked no more often than the caches allow."""

    def __init__(
        self, auth_url: str, api_url: str, email: str, pin: str, clock: Callable[[], float] = time.monotonic
    ) -> None:
        self._auth_url, self._api_url, self._email, self._pin, self._clock = auth_url, api_url, email, pin, clock
        self._token: Token | None = None
        self._gyms: tuple[float, dict[int, str]] | None = None
        self._attendance: dict[int, tuple[float, int]] = {}
        self._failed_at: float | None = None

    def _send(self, request: urllib.request.Request) -> bytes:
        with _OPENER.open(request, timeout=30) as response:
            body: bytes = response.read()
            return body

    def _sign_in(self) -> Token:
        token = parse_token(self._send(token_request(self._auth_url, self._email, self._pin)), self._clock())
        self._token = token
        return token

    def _get(self, path: str) -> bytes:
        token = self._token
        if token is None or not token_is_fresh(token, self._clock()):
            token = self._sign_in()
        try:
            return self._send(api_request(self._api_url, path, token))
        except urllib.error.HTTPError as e:
            if e.code != 401:
                raise
        # PureGym can end a token's session before it expires: sign in again, once.
        return self._send(api_request(self._api_url, path, self._sign_in()))

    def _fetch(self, path: str, parse: Callable[[bytes], T]) -> T:
        now = self._clock()
        if self._failed_at is not None and now - self._failed_at < RETRY_AFTER_SECONDS:
            raise Waiting(f"PureGym failed {now - self._failed_at:.0f} seconds ago, so it isn't being asked again yet")
        try:
            result = parse(self._get(path))
        except UPSTREAM_ERRORS:
            # From when it failed, which may be well after the attempt began.
            self._failed_at = self._clock()
            raise
        self._failed_at = None
        return result

    # Each cache's age counts from when its answer arrived, so that a slow sign-in before a request
    # can't bring the next request closer to it.
    def gyms(self) -> dict[int, str]:
        if self._gyms is None or self._clock() - self._gyms[0] > GYMS_CACHE_SECONDS:
            gyms = self._fetch("/v2/gyms/", parse_gyms)
            self._gyms = (self._clock(), gyms)
        return self._gyms[1]

    def attendance(self, gym_id: int) -> int:
        cached = self._attendance.get(gym_id)
        if cached is None or self._clock() - cached[0] > ATTENDANCE_CACHE_SECONDS:
            people = self._fetch(f"/v2/gymSessions/gym?gymId={gym_id}", parse_attendance)
            cached = (self._clock(), people)
            self._attendance[gym_id] = cached
        return cached[1]

    def redact(self, text: str) -> str:
        """The text without the member's credentials or token, which an exception may quote."""
        for secret in (self._token.value if self._token else "", self._pin, self._email):
            if secret:
                text = text.replace(secret, "[redacted]")
        return text


def _gym_id(text: str) -> int | None:
    try:
        return int(text)
    except ValueError:
        return None


def respond(puregym: PureGym, path: str, query: dict[str, list[str]]) -> tuple[int, str]:
    """The status and text with which to answer a request for this path and query."""
    if path == "/gym-mapping":
        return 200, "".join(f"{gym_id}: {name}\n" for gym_id, name in puregym.gyms().items())

    if path == "/fullness":
        ids, names = query.get("gym_id", []), query.get("gym_name", [])
        if len(ids) + len(names) > 1:
            return 400, "Send at most one gym_id or gym_name\n"
        note = ""
        if names:
            gyms = puregym.gyms()
            by_name = {name.casefold(): gym_id for gym_id, name in gyms.items()}
            closest = difflib.get_close_matches(names[0].casefold(), by_name, n=1)
            if not closest:
                return 404, f"No gym is called anything like {names[0]}\n"
            gym_id = by_name[closest[0]]
            if closest[0] != names[0].casefold():
                note = f"No gym is called {names[0]}, so this is the closest: {gyms[gym_id]}\n"
        elif ids:
            parsed = _gym_id(ids[0])
            if parsed is None:
                return 400, "gym_id must be a number\n"
            gym_id = parsed
        else:
            gym_id = DEFAULT_GYM
        name = puregym.gyms().get(gym_id)
        if name is None:
            return 404, f"No gym has ID {gym_id}\n"
        return 200, f"{note}{puregym.attendance(gym_id)} people are in {name}\n"

    if path == "/fullness-prometheus":
        ids = query.get("gym_id", [])
        gym_ids = [gym_id for gym_id in map(_gym_id, ids) if gym_id is not None]
        if not ids or len(gym_ids) != len(ids):
            return 400, "Send one or more gym_id, each a number\n"
        gyms = puregym.gyms()
        unknown = [str(gym_id) for gym_id in gym_ids if gym_id not in gyms]
        if unknown:
            return 404, f"No gyms have these IDs: {' '.join(unknown)}\n"
        return 200, prometheus_text([(gyms[gym_id], puregym.attendance(gym_id)) for gym_id in gym_ids])

    return 404, "Endpoints: /fullness /fullness-prometheus /gym-mapping\n"


def answer(puregym: PureGym, path: str, query: dict[str, list[str]]) -> tuple[int, str]:
    """As respond, but with PureGym's failures as answers rather than exceptions."""
    try:
        return respond(puregym, path, query)
    except Waiting as e:
        return 503, f"{e}\n"
    except UPSTREAM_ERRORS as e:
        # Anyone can ask, and an exception's message can quote a request's headers, so the answer
        # gives only the kind of failure, and the log the rest, without the credentials.
        print(f"PureGym's API failed: {puregym.redact(repr(e))}", file=sys.stderr)
        kind = f"HTTP {e.code}" if isinstance(e, urllib.error.HTTPError) else type(e).__name__
        return 502, f"PureGym's API failed: {kind}\n"


def serve(puregym: PureGym, raw_path: str) -> tuple[int, str]:
    """The answer to a request for this path, query and all."""
    url = urllib.parse.urlparse(raw_path)
    # An empty gym_id is a mistake, not the same as asking for no gym.
    return answer(puregym, url.path, urllib.parse.parse_qs(url.query, keep_blank_values=True))


def handler(puregym: PureGym) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            status, text = serve(puregym, self.path)
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write(text.encode())

    return Handler


def main() -> None:
    def secret(variable: str) -> str:
        with open(os.environ[variable], encoding="utf-8") as f:
            return f.read().strip()

    puregym = PureGym(os.environ["PUREGYM_AUTH_URL"], os.environ["PUREGYM_API_URL"], secret("PUREGYM_EMAIL_FILE"), secret("PUREGYM_PIN_FILE"))
    HTTPServer(("0.0.0.0", int(os.environ["PUREGYM_PORT"])), handler(puregym)).serve_forever()


if __name__ == "__main__":
    main()
