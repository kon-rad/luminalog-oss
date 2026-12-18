import { z } from 'zod'

// Only opaque IDs. No file paths, titles or document bodies.
const id = z.string().min(1).max(512).regex(/^[^,\x00/\\]+$/)
export const fileLinks = z.array(id).max(128).transform(ids => [...new Set(ids)])
export const fileFilter = z.object({
  itemId: id.optional(),
  itemType: z.string().min(1).max(40).optional(),
  entryType: z.string().min(1).max(40).optional(),
  updatedSinceMs: z.number().int().min(0).max(8640000000000000).optional(),
  linksTo: id.optional(),
  linkedFrom: id.optional(),
}).strict()
export const filePage = fileFilter.extend({ after: id.optional() })
export type FileFilter = z.infer<typeof filePage>
