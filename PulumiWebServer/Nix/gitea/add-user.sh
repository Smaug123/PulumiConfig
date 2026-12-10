#!/bin/sh

TMPFILE=$(mktemp)
PASSWORD=$(cat /run/secrets/gitea_admin_password)
GITEA_ADMIN_USERNAME=$(cat /run/secrets/gitea_admin_username)
GITEA_ADMIN_EMAIL=$(cat /run/secrets/gitea_admin_email)
set +e
GITEA_API="http://localhost:${GITEA_PORT}/api/v1"

wait_for_api() {
  echo "Waiting for Gitea API..."
  while ! curl -sf "${GITEA_API}/version" >/dev/null 2>&1; do
    sleep 2
  done
  echo "Gitea API ready"
}

while [ ! -e /preserve/gitea/data/custom/conf/app.ini ]; do
  sleep 5
done
$GITEA migrate -c /preserve/gitea/data/custom/conf/app.ini
$GITEA admin user create --admin \
  --username "$GITEA_ADMIN_USERNAME" \
  --password "$PASSWORD" \
  --email "$GITEA_ADMIN_EMAIL" \
  >"$TMPFILE" 2>&1
EXITCODE=$?
if [ $EXITCODE -eq 1 ]; then
  if grep 'already exists' "$TMPFILE" 2>/dev/null 1>/dev/null; then
    # Creating the admin leaves the password of one which exists as it was, but it may have changed.
    wait_for_api
    if curl -sf -u "${GITEA_ADMIN_USERNAME}:${PASSWORD}" "${GITEA_API}/user" >/dev/null 2>&1; then
      EXITCODE=0
    else
      $GITEA admin user change-password \
        --username "$GITEA_ADMIN_USERNAME" \
        --password "$PASSWORD" \
        --must-change-password=false
      EXITCODE=$?
    fi
  fi
fi
cat "$TMPFILE"
rm "$TMPFILE"
# What follows signs in as the admin, and takes a failure to sign in to mean that Woodpecker's
# application is gone, so it mustn't run unless the admin is as the secrets say.
if [ $EXITCODE -ne 0 ]; then
  exit $EXITCODE
fi

# Create Woodpecker OAuth2 application if configured
if [ -n "$WOODPECKER_OAUTH_REDIRECT" ]; then
  OAUTH_ID_FILE="/preserve/gitea/data/woodpecker-oauth-id"
  OAUTH_SECRET_FILE="/preserve/gitea/data/woodpecker-oauth-secret"

  write_credential() {
    printf '%s\n' "$2" > "$1.new" && chmod 640 "$1.new" && mv "$1.new" "$1"
  }

  wait_for_api

  # Check if OAuth app already exists (by checking if we have stored credentials)
  if [ -f "$OAUTH_ID_FILE" ] && [ -f "$OAUTH_SECRET_FILE" ]; then
    EXISTING_ID=$(cat "$OAUTH_ID_FILE")
    # Only a listing which Gitea gave, and which lacks the app, shows that the app is gone.
    if ! APPS=$(curl -sf -u "${GITEA_ADMIN_USERNAME}:${PASSWORD}" "${GITEA_API}/user/applications/oauth2"); then
      echo "Couldn't list the OAuth apps, so keeping the stored credentials"
      exit 1
    fi
    echo "$APPS" | jq -e --arg id "$EXISTING_ID" 'any(.[]; .client_id == $id)' >/dev/null
    case $? in
      0)
        echo "Woodpecker OAuth app already exists with client_id: ${EXISTING_ID}"
        ;;
      1)
        # Stored credentials are stale, remove them so we create a new app
        rm -f "$OAUTH_ID_FILE" "$OAUTH_SECRET_FILE"
        ;;
      *)
        echo "Couldn't read the OAuth apps, so keeping the stored credentials"
        exit 1
        ;;
    esac
  fi

  # Create the OAuth app if we don't have valid credentials
  if [ ! -f "$OAUTH_ID_FILE" ] || [ ! -f "$OAUTH_SECRET_FILE" ]; then
    echo "Creating Woodpecker OAuth2 application..."
    if RESPONSE=$(curl -sf -X POST \
      -u "${GITEA_ADMIN_USERNAME}:${PASSWORD}" \
      -H "Content-Type: application/json" \
      -d "{\"name\": \"Woodpecker CI\", \"redirect_uris\": [\"${WOODPECKER_OAUTH_REDIRECT}\"], \"confidential_client\": true}" \
      "${GITEA_API}/user/applications/oauth2"); then
      CLIENT_ID=$(echo "$RESPONSE" | jq -r '.client_id')
      CLIENT_SECRET=$(echo "$RESPONSE" | jq -r '.client_secret')

      if [ -n "$CLIENT_ID" ] && [ "$CLIENT_ID" != "null" ] && [ -n "$CLIENT_SECRET" ] && [ "$CLIENT_SECRET" != "null" ]; then
        # The id's presence means the pair is complete: Woodpecker's server starts when it's
        # written. So any old id goes first, then the secret, then the id, each renamed into place so
        # that it's never seen half-written. A run which stops partway leaves no id, and the next
        # run makes a new application.
        if rm -f "$OAUTH_ID_FILE" && write_credential "$OAUTH_SECRET_FILE" "$CLIENT_SECRET" && write_credential "$OAUTH_ID_FILE" "$CLIENT_ID"; then
          echo "Woodpecker OAuth app created with client_id: ${CLIENT_ID}"
        else
          echo "Failed to write the OAuth credentials"
          EXITCODE=1
        fi
      else
        echo "Failed to parse OAuth response: $RESPONSE"
        EXITCODE=1
      fi
    else
      echo "Failed to create OAuth app"
      EXITCODE=1
    fi
  fi
fi

exit $EXITCODE
