CREATE TABLE books (
    id bigint AUTO_INCREMENT PRIMARY KEY,
    author_id bigint NOT NULL,
    title varchar(100) NOT NULL DEFAULT 'a;b',
    FOREIGN KEY (author_id) REFERENCES authors (id)
);
CREATE INDEX books_author ON books (author_id);
