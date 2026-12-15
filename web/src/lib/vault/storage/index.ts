// Vault object storage for the web app. `SignedUrlObjectStore` is the codec's
// ObjectStore over the object URL route. This module has no Firebase import;
// `createSessionVaultStore` in `./sessionStore` binds the store to the
// signed-in user and is imported from there.

export * from './objectUrls'
export {
  SignedUrlObjectStore,
  contentTypeFor,
  URL_EXPIRY_MARGIN_MS,
  type SignedUrlStoreOptions,
} from './signedUrlStore'
