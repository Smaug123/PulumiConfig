"""Serves how many people are in PureGym's gyms, for Prometheus to scrape.

It signs in to PureGym's API as one member, with the email address and PIN in the files which
PUREGYM_EMAIL_FILE and PUREGYM_PIN_FILE name, and keeps the token until a minute before it expires.
However often it's asked, it asks PureGym for each gym's attendance at most every 30 seconds and
for the list of gyms at most once a day, and it serves one request at a time.

PureGym publishes no API. These are the version 2 endpoints which its app uses, as other members'
clients do; PureGym turned off version 1 in 2025.
"""

import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, HTTPServer
from typing import Any, Callable

# Says what this is, rather than passing itself off as PureGym's app.
USER_AGENT = "puregym-attendance-chart/1.0 (one member's own chart of their gym's attendance)"
ATTENDANCE_CACHE_SECONDS = 30
GYMS_CACHE_SECONDS = 24 * 60 * 60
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


class PureGym:
    """PureGym's API as one member sees it, asked no more often than the caches allow."""

    def __init__(
        self, auth_url: str, api_url: str, email: str, pin: str, clock: Callable[[], float] = time.monotonic
    ) -> None:
        self._auth_url, self._api_url, self._email, self._pin, self._clock = auth_url, api_url, email, pin, clock
        self._token: Token | None = None
        self._gyms: tuple[float, dict[int, str]] | None = None
        self._attendance: dict[int, tuple[float, int]] = {}

    def _send(self, request: urllib.request.Request) -> bytes:
        with urllib.request.urlopen(request, timeout=30) as response:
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

    def gyms(self) -> dict[int, str]:
        now = self._clock()
        if self._gyms is None or now - self._gyms[0] > GYMS_CACHE_SECONDS:
            self._gyms = (now, parse_gyms(self._get("/v2/gyms/")))
        return self._gyms[1]

    def attendance(self, gym_id: int) -> int:
        now = self._clock()
        cached = self._attendance.get(gym_id)
        if cached is None or now - cached[0] > ATTENDANCE_CACHE_SECONDS:
            cached = (now, parse_attendance(self._get(f"/v2/gymSessions/gym?gymId={gym_id}")))
            self._attendance[gym_id] = cached
        return cached[1]


def respond(puregym: PureGym, path: str, query: dict[str, list[str]]) -> tuple[int, str]:
    """The status and text with which to answer a request for this path and query."""
    if path == "/gym-mapping":
        return 200, "".join(f"{gym_id}: {name}\n" for gym_id, name in puregym.gyms().items())

    if path == "/fullness":
        ids, names = query.get("gym_id", []), query.get("gym_name", [])
        if len(ids) + len(names) > 1:
            return 400, "Send at most one gym_id or gym_name\n"
        if names:
            matches = [gym_id for gym_id, name in puregym.gyms().items() if name.casefold() == names[0].casefold()]
            if not matches:
                return 404, f"No gym is called {names[0]}\n"
            gym_id = matches[0]
        elif ids:
            if not ids[0].isdigit():
                return 400, "gym_id must be a number\n"
            gym_id = int(ids[0])
        else:
            gym_id = DEFAULT_GYM
        name = puregym.gyms().get(gym_id)
        if name is None:
            return 404, f"No gym has ID {gym_id}\n"
        return 200, f"{puregym.attendance(gym_id)} people are in {name}\n"

    if path == "/fullness-prometheus":
        ids = query.get("gym_id", [])
        if not ids or not all(i.isdigit() for i in ids):
            return 400, "Send one or more gym_id, each a number\n"
        gyms = puregym.gyms()
        unknown = [i for i in ids if int(i) not in gyms]
        if unknown:
            return 404, f"No gyms have these IDs: {' '.join(unknown)}\n"
        return 200, prometheus_text([(gyms[int(i)], puregym.attendance(int(i))) for i in ids])

    return 404, "Endpoints: /fullness /fullness-prometheus /gym-mapping\n"


def handler(puregym: PureGym) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            url = urllib.parse.urlparse(self.path)
            try:
                status, text = respond(puregym, url.path, urllib.parse.parse_qs(url.query))
            # An HTTP error, a timeout or an unreachable server are all OSErrors, and an answer
            # which isn't what this expects is a ValueError.
            except (OSError, ValueError) as e:
                status, text = 502, f"PureGym's API failed: {e}\n"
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
