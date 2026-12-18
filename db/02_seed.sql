-- Sample data: 10 categories and about 300 random expenses over the last year.
-- Expenses are only added to an empty table, so running this again is safe.

INSERT INTO categories (name) VALUES
    ('Groceries'), ('Dining'), ('Transport'), ('Housing'), ('Utilities'),
    ('Entertainment'), ('Health'), ('Shopping'), ('Travel'), ('Other')
ON CONFLICT (name) DO NOTHING;

WITH cats AS (
    SELECT array_agg(id ORDER BY id) AS ids FROM categories
)
INSERT INTO expenses (amount, category_id, spent_on, note)
SELECT
    round((2 + random() * 148)::numeric, 2),
    cats.ids[1 + floor(random() * array_length(cats.ids, 1))::int],
    CURRENT_DATE - (random() * 364)::int,
    CASE WHEN random() < 0.2 THEN 'Sample expense #' || g END
FROM generate_series(1, 300) AS g, cats
WHERE NOT EXISTS (SELECT 1 FROM expenses);
