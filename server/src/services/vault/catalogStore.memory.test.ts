import { catalogStoreContract } from './catalogStore.contract'
import { MemoryCatalogStore } from './catalogStore.memory'

catalogStoreContract('memory', () => new MemoryCatalogStore())
