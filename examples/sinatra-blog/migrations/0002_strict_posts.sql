CREATE TABLE posts_strict (
  id INTEGER PRIMARY KEY,
  slug TEXT NOT NULL UNIQUE,
  title TEXT NOT NULL,
  body TEXT NOT NULL
) STRICT;

INSERT INTO posts_strict (id, slug, title, body)
  SELECT id, slug, title, body FROM posts;
DROP TABLE posts;
ALTER TABLE posts_strict RENAME TO posts;
