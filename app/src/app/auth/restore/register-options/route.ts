import type { NextRequest } from 'next/server';
import { handleRegisterOptions } from '@/lib/restoreCredentials';

export const dynamic = 'force-dynamic';

export async function POST(request: NextRequest) {
  return handleRegisterOptions(request);
}
