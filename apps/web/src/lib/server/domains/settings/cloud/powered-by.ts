import type { CloudConfig } from './cloud.types'

/**
 * Whether the "Powered by Quackback" badge should render on the portal,
 * widget, and branded emails.
 *
 * The DBolt self-hosted distribution hides it without changing cloud behavior.
 */
export function shouldShowPoweredBy(config: CloudConfig): boolean {
  if (!config.enabled) return false
  return config.entitlements.hideBranding !== true
}
