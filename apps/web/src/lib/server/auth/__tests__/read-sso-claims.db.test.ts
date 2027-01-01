// @vitest-environment node
/**
 * Which linked account the claim read follows, against real Postgres: a person
 * may hold two accounts at one provider (two identities on one address), and
 * the read must use the one that just signed in.
 */
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { createId, type UserId } from '@quackback/ids'
import { createDbTestFixture, testDb } from '@/lib/server/__tests__/db-test-fixture'
import { account, user } from '@/lib/server/db'
import { readSsoClaimsWithProvenance } from '../read-sso-claims'
import { stashResolvedClaims } from '../resolved-claims-stash'

vi.mock('@/lib/server/db', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/server/db')>()),
  db: (await import('@/lib/server/__tests__/db-test-fixture')).testDb,
}))

const fixture = await createDbTestFixture({
  probe: async (db) => {
    await db.select({ id: account.id }).from(account).limit(0)
  },
})
const PROVIDER = 'oidc_two_identities'

describe.skipIf(!fixture.available)('readSsoClaimsWithProvenance', () => {
  beforeEach(fixture.begin)
  afterEach(fixture.rollback)
  afterAll(fixture.close)

  async function personWithTwoAccounts(signedInAgain: 'older' | 'newer') {
    const userId = createId('user') as UserId
    await testDb
      .insert(user)
      .values({ id: userId, name: 'Two Identities', email: `${userId}@oidc.test` })
    const signedIn = new Date('2027-01-01T12:00:00Z')
    const before = new Date('2026-12-24T12:00:00Z')
    await testDb.insert(account).values([
      {
        id: createId('account'),
        userId,
        providerId: PROVIDER,
        accountId: `older-${userId}`,
        createdAt: new Date('2026-12-05T12:00:00Z'),
        updatedAt: signedInAgain === 'older' ? signedIn : before,
      },
      {
        id: createId('account'),
        userId,
        providerId: PROVIDER,
        accountId: `newer-${userId}`,
        createdAt: new Date('2026-12-20T12:00:00Z'),
        updatedAt: signedInAgain === 'newer' ? signedIn : before,
      },
    ])
    stashResolvedClaims(PROVIDER, `${signedInAgain}-${userId}`, {
      claims: { from: signedInAgain },
      profile: { generatedNames: [], emailVerified: true },
    })
    return userId
  }

  it.each(['older', 'newer'] as const)(
    'reads the %s of two accounts when that one just signed in',
    async (which) => {
      const userId = await personWithTwoAccounts(which)
      expect(await readSsoClaimsWithProvenance(userId, PROVIDER)).toMatchObject({
        fresh: true,
        claims: { from: which },
        profile: { emailVerified: true },
      })
    }
  )
})
