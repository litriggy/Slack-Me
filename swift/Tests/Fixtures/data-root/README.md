A synthetic SlackMe data root for the Swift tests (TempDataRoot copies it to a temp dir and points SLACKME_DATA_ROOT at
the copy). Principal "Alex", workspace example.slack.com, and only fake ids (U0FAKEUSER1, C0FAKECHAN1, …). No .env: the
tests never read a real install's config, state or secrets.
