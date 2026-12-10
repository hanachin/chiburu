CREATE TABLE IF NOT EXISTS posts (
  id INTEGER PRIMARY KEY,
  slug TEXT NOT NULL UNIQUE,
  title TEXT NOT NULL,
  body TEXT NOT NULL
);

INSERT OR IGNORE INTO posts (slug, title, body) VALUES
  ('hello-chiburu', 'Hello, Chiburu!', 'This post is stored in D1 and rendered by Sinatra.'),
  ('island-notes', 'Island notes', 'A short note from Okinawa.');
