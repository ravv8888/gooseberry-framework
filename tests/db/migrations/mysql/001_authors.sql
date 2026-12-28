-- One statement; this is not another.
CREATE TABLE authors (
    id bigint AUTO_INCREMENT PRIMARY KEY, /* ; */
    email varchar(100) NOT NULL UNIQUE,
    age integer NOT NULL CHECK (age > 0)
);
