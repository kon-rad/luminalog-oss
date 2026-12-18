-- Optional outgoing IDs live on the source row. Backlinks need no second write.
CREATE INDEX vault_items_links ON vault_items USING gin ((flags -> 'links'))
  WHERE NOT deleted AND flags ? 'links';
