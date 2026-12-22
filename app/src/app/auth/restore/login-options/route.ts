import { handleLoginOptions } from '@/lib/restoreCredentials';

export const dynamic = 'force-dynamic';

export async function POST() {
  return handleLoginOptions();
}
